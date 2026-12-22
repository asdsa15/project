// LifeOS v1.9 finance-app —— 报销 / 垫付 / 核销 App 端自动化验收。
//
// 覆盖（纯函数 + 服务层契约 + widget 流程）：
//  1) 纯函数：元↔分换算（(double*100).round）、两位小数 / >0 / ≤1e11 分上限校验、千分位展示；
//  2) FinanceService 契约：fromState 注入的 baseUrl / X-API-Key、status 查询参数、
//     `{error:{code,message}}` 新包络与旧包络解析、409 reimbursement_has_settlements 友好文案；
//  3) 列表页：汇总（待报销应收总额 + 各状态笔数）、卡片字段、状态徽标、到期/逾期、备注、进度；
//  4) 状态筛选 chips 重新请求对应 status；下拉刷新重新拉取；
//  5) 空态「还没有报销单」；错误态 + 重试恢复；
//  6) 新建：垫付交易下拉仅列本人已确认支出，选中自动带金额；非法金额/空标题内联提示且不发请求；
//     123.45 → expected_amount_cents=12345，日期选择器、对方、备注、source_txn_id 正确入 body；
//     成功后返回列表刷新 + SnackBar；
//  7) 详情 + 记到账：默认剩余金额/今日；收入交易下拉仅列本人已确认收入；body 断言 amount_cents /
//     txn_id / settled_at；部分到账 → 已结清后按钮禁用；超剩余 400 显示服务端原文；409 状态错误内联展示；
//  8) 核销剩余：二次确认说明个人承担、取消不发请求、确认后调用 write-off 并更新为已核销；
//     409 状态错误提示后刷新恢复；
//  9) 删除：二次确认、取消不发请求、确认后 DELETE 回列表；有到账记录 409 展示「已有到账记录，请改为核销剩余」；
// 10) 编辑：无结算可改金额；已有到账时金额只读并提示，仍可改标题/备注；PATCH 409 reimbursement_locked
//     展示后重试成功。
//
// 用 package:http/testing.dart 的 MockClient 包一层内存假服务端 _Backend：按服务端契约校验并计算
// summary / remaining / status / settlements，测试断言 App 实际发出的请求方法、路径与 body。

import 'dart:convert';

// 与项目其余测试保持一致使用 flutter/material。
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lifeos_app/pages/reimbursements_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/finance_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

/* -------------------------------------------------------------------------- */
/*                              夹具与小工具                                    */
/* -------------------------------------------------------------------------- */

String _two(int v) => v.toString().padLeft(2, '0');
String _ymd(DateTime d) => '${d.year.toString().padLeft(4, '0')}-${_two(d.month)}-${_two(d.day)}';
String _yuan(int cents) => (cents / 100).toStringAsFixed(2);

http.Response _json(int status, Object body) => http.Response.bytes(
      utf8.encode(jsonEncode(body)),
      status,
      headers: const {'content-type': 'application/json; charset=utf-8'},
    );

http.Response _err(int status, String code, String message) =>
    _json(status, {'error': {'code': code, 'message': message}});

/// 一条被记录的请求（用于断言 App 实际发出的内容）。
class _Req {
  _Req(this.method, this.url, this.bodyText, this.headers);
  final String method;
  final Uri url;
  final String bodyText;
  final Map<String, String> headers;

  String get path => url.path;

  Map<String, dynamic> get json {
    if (bodyText.trim().isEmpty) return <String, dynamic>{};
    final decoded = jsonDecode(bodyText);
    return decoded is Map ? Map<String, dynamic>.from(decoded) : <String, dynamic>{};
  }
}

/// 报销单 view 夹具：字段与 `GET /api/reimbursements/:id` 返回一致，remaining/派生金额自动算好。
Map<String, dynamic> _view({
  required String id,
  String title = '差旅垫付',
  String status = 'open',
  int expectedCents = 12345,
  int settledCents = 0,
  int writtenOffCents = 0,
  String? counterparty = '公司财务部',
  String? dueDate,
  String? note,
  String? sourceTxnId,
  Map<String, dynamic>? sourceTxn,
  List<Map<String, dynamic>> settlements = const [],
  String createdAt = '2026-11-01T02:00:00.000Z',
  String? updatedAt,
}) {
  final remaining = expectedCents - settledCents - writtenOffCents;
  return <String, dynamic>{
    'id': id,
    'title': title,
    'counterparty': counterparty,
    'due_date': dueDate,
    'note': note,
    'attachment_url': null,
    'source_txn_id': sourceTxnId,
    'source_txn': sourceTxn,
    'expected_amount_cents': expectedCents,
    'settled_amount_cents': settledCents,
    'written_off_cents': writtenOffCents,
    'remaining_cents': remaining,
    'status': status,
    'expected_amount': expectedCents / 100.0,
    'settled_amount': settledCents / 100.0,
    'written_off_amount': writtenOffCents / 100.0,
    'remaining_amount': remaining / 100.0,
    'created_at': createdAt,
    'updated_at': updatedAt ?? createdAt,
    'deleted_at': null,
    'settlements': <Map<String, dynamic>>[...settlements],
  };
}

Map<String, dynamic> _settlement(
  String id,
  int amountCents, {
  String? txnId,
  String settledAt = '2026-11-10T04:00:00.000Z',
  String reimbursementId = 'r1',
}) =>
    <String, dynamic>{
      'id': id,
      'reimbursement_id': reimbursementId,
      'txn_id': txnId,
      'amount_cents': amountCents,
      'amount': amountCents / 100.0,
      'settled_at': settledAt,
    };

Map<String, dynamic> _tx({
  required String id,
  required String type,
  required double amount,
  required String category,
  String owner = 'me',
  String confirm = 'confirmed',
  String? deletedAt,
}) =>
    <String, dynamic>{
      'id': id,
      'type': type,
      'amount': amount,
      'category': category,
      'note': '$category-备注',
      'owner_id': owner,
      'confirm_status': confirm,
      'occurred_at': '2026-11-02T04:00:00.000Z',
      'created_at': '2026-11-02T04:00:00.000Z',
      'deleted_at': deletedAt,
    };

/// 内存假服务端：语义对齐 `server/src/routes/reimburse.ts`（只实现 App 用到的 7 个接口）。
/// 记录全部请求；[intercept] 可先于默认行为返回自定义响应（用于模拟并发 409 等）。
class _Backend {
  _Backend({List<Map<String, dynamic>> seed = const [], this.txns = const []}) {
    for (final r in seed) {
      items[r['id'] as String] = Map<String, dynamic>.from(r);
    }
    client = MockClient(_onRequest);
  }

  final Map<String, Map<String, dynamic>> items = <String, Map<String, dynamic>>{};
  /// 服务端已知的交易（用于校验 settle 的 txn_id 归属并回填来源交易）。
  final List<Map<String, dynamic>> txns;
  final List<_Req> requests = <_Req>[];
  late final http.Client client;
  Future<http.Response?> Function(_Req req)? intercept;
  int _idSeq = 0;
  int _settleSeq = 0;

  List<_Req> get _writes => requests.where((r) => r.method != 'GET').toList(growable: false);
  List<_Req> get settlePosts => requests.where((r) => r.method == 'POST' && r.path.endsWith('/settle')).toList(growable: false);
  List<_Req> get writeOffPosts => requests.where((r) => r.method == 'POST' && r.path.endsWith('/write-off')).toList(growable: false);
  List<_Req> get patchRequests => requests.where((r) => r.method == 'PATCH').toList(growable: false);
  List<_Req> get deleteRequests => requests.where((r) => r.method == 'DELETE').toList(growable: false);

  Future<http.Response> _onRequest(http.Request request) async {
    final req = _Req(
      request.method,
      request.url,
      utf8.decode(request.bodyBytes, allowMalformed: true),
      Map<String, String>.from(request.headers),
    );
    requests.add(req);
    final custom = intercept;
    if (custom != null) {
      final resp = await custom(req);
      if (resp != null) return resp;
    }
    return _handle(req);
  }

  http.Response _handle(_Req req) {
    final segs = req.url.pathSegments;
    if (segs.length < 2 || segs[0] != 'api' || segs[1] != 'reimbursements') {
      return _err(404, 'not_found', '接口不存在');
    }
    if (segs.length == 2) {
      if (req.method == 'GET') return _list(req);
      if (req.method == 'POST') return _create(req);
      return _err(405, 'method_not_allowed', '不支持的请求方法');
    }
    final id = segs[2];
    final item = items[id];
    if (segs.length == 3) {
      if (req.method == 'GET') {
        if (item == null) return _err(404, 'reimbursement_not_found', '报销单不存在或已被删除');
        return _json(200, item);
      }
      if (req.method == 'PATCH') {
        if (item == null) return _err(404, 'reimbursement_not_found', '报销单不存在或已被删除');
        return _update(item, req.json);
      }
      if (req.method == 'DELETE') {
        if (item == null) return _err(404, 'reimbursement_not_found', '报销单不存在或已被删除');
        if ((item['settlements'] as List).isNotEmpty) {
          // 服务端原文比 UI 文案长：App 必须按 code 映射为产品指定的友好文案。
          return _err(409, 'reimbursement_has_settlements', '该报销单已有结算记录，不能删除（如仅需放弃剩余应收请使用核销）');
        }
        items.remove(id);
        return _json(200, {'deleted': true, 'id': id});
      }
    }
    if (segs.length == 4 && req.method == 'POST') {
      if (item == null) return _err(404, 'reimbursement_not_found', '报销单不存在或已被删除');
      if (segs[3] == 'settle') return _settle(item, req.json);
      if (segs[3] == 'write-off') return _writeOff(item, req.json);
    }
    return _err(404, 'not_found', '接口不存在');
  }

  void _fixAmounts(Map<String, dynamic> it) {
    final expected = it['expected_amount_cents'] as int;
    final settled = it['settled_amount_cents'] as int;
    final written = it['written_off_cents'] as int;
    final remaining = expected - settled - written;
    it['remaining_cents'] = remaining;
    it['expected_amount'] = expected / 100.0;
    it['settled_amount'] = settled / 100.0;
    it['written_off_amount'] = written / 100.0;
    it['remaining_amount'] = remaining / 100.0;
  }

  Map<String, dynamic> _summary() {
    var open = 0, partial = 0, settled = 0, writtenOff = 0, outstanding = 0, receivable = 0;
    for (final it in items.values) {
      switch (it['status']) {
        case 'open':
          open++;
          outstanding++;
          receivable += it['remaining_cents'] as int;
        case 'partial':
          partial++;
          outstanding++;
          receivable += it['remaining_cents'] as int;
        case 'settled':
          settled++;
        case 'written_off':
          writtenOff++;
      }
    }
    return <String, dynamic>{
      'all': items.length,
      'open': open,
      'partial': partial,
      'settled': settled,
      'written_off': writtenOff,
      'outstanding': outstanding,
      'receivable_total_cents': receivable,
      'receivable_total': receivable / 100.0,
    };
  }

  http.Response _list(_Req req) {
    final status = req.url.queryParameters['status'] ?? 'all';
    final all = items.values.toList(growable: false);
    final List<Map<String, dynamic>> filtered;
    switch (status) {
      case 'all':
        filtered = all;
      case 'open':
        filtered = all.where((it) => it['status'] == 'open' || it['status'] == 'partial').toList();
      case 'partial':
        filtered = all.where((it) => it['status'] == 'partial').toList();
      default:
        filtered = all.where((it) => it['status'] == status).toList();
    }
    final summary = _summary();
    return _json(200, <String, dynamic>{
      'items': filtered,
      'count': filtered.length,
      'summary': summary,
      'receivables': <String, dynamic>{
        'all': summary['outstanding'],
        'open': summary['open'],
        'partial': summary['partial'],
        'settled': 0,
        'written_off': 0,
        'outstanding': summary['outstanding'],
        'receivable_total_cents': summary['receivable_total_cents'],
        'receivable_total': summary['receivable_total'],
      },
    });
  }

  http.Response _create(_Req req) {
    final body = req.json;
    final title = (body['title'] as String?)?.trim() ?? '';
    if (title.isEmpty) return _err(400, 'invalid_body', 'title 不能为空');
    final exp = body['expected_amount_cents'];
    if (exp is! int || exp <= 0) return _err(400, 'invalid_amount', 'expected_amount_cents 必须大于 0（分）');
    String? sourceId;
    Map<String, dynamic>? sourceTxn;
    if (body['source_txn_id'] != null) {
      sourceId = body['source_txn_id'].toString();
      for (final t in txns) {
        if (t['id'] == sourceId) sourceTxn = Map<String, dynamic>.from(t);
      }
      if (sourceTxn == null) return _err(404, 'source_txn_not_found', '关联的源交易不存在');
    }
    _idSeq++;
    final id = 'r-new-$_idSeq';
    const now = '2026-12-20T05:00:00.000Z';
    String? opt(dynamic v) {
      final s = (v as String?)?.trim() ?? '';
      return s.isEmpty ? null : s;
    }

    final item = <String, dynamic>{
      'id': id,
      'title': title,
      'counterparty': opt(body['counterparty']),
      'due_date': opt(body['due_date']),
      'note': opt(body['note']),
      'attachment_url': null,
      'source_txn_id': sourceId,
      'source_txn': sourceTxn,
      'expected_amount_cents': exp,
      'settled_amount_cents': 0,
      'written_off_cents': 0,
      'status': 'open',
      'created_at': now,
      'updated_at': now,
      'deleted_at': null,
      'settlements': <Map<String, dynamic>>[],
    };
    _fixAmounts(item);
    items[id] = item;
    return _json(201, item);
  }

  http.Response _update(Map<String, dynamic> item, Map<String, dynamic> body) {
    final next = Map<String, dynamic>.from(item);
    if (body.containsKey('title')) {
      final t = (body['title'] as String?)?.trim() ?? '';
      if (t.isEmpty) return _err(400, 'invalid_body', 'title 不能为空');
      next['title'] = t;
    }
    for (final k in const ['counterparty', 'note', 'attachment_url']) {
      if (body.containsKey(k)) {
        final s = (body[k] as String?)?.trim() ?? '';
        next[k] = s.isEmpty ? null : s;
      }
    }
    if (body.containsKey('due_date')) {
      final s = (body['due_date'] as String?)?.trim() ?? '';
      next['due_date'] = s.isEmpty ? null : s;
    }
    if (body.containsKey('expected_amount_cents')) {
      final v = body['expected_amount_cents'];
      if (v is! int || v <= 0) return _err(400, 'invalid_amount', 'expected_amount_cents 必须大于 0（分）');
      if (v != item['expected_amount_cents']) {
        final locked = item['status'] != 'open' ||
            (item['settlements'] as List).isNotEmpty ||
            (item['settled_amount_cents'] as int) > 0 ||
            (item['written_off_cents'] as int) > 0;
        if (locked) return _err(409, 'reimbursement_locked', '已发生结算或核销的报销单不可修改预计金额');
        next['expected_amount_cents'] = v;
        _fixAmounts(next);
      }
    }
    next['updated_at'] = '2026-12-20T07:00:00.000Z';
    items[item['id'] as String] = next;
    return _json(200, next);
  }

  http.Response _settle(Map<String, dynamic> item, Map<String, dynamic> body) {
    final amount = body['amount_cents'];
    if (amount is! int || amount <= 0) return _err(400, 'invalid_amount', 'amount_cents 必须大于 0（分）');
    final status = item['status'];
    if (status == 'settled') return _err(409, 'reimbursement_settled', '报销单已结清，不能继续结算');
    if (status == 'written_off') return _err(409, 'reimbursement_written_off', '报销单已核销，不能继续结算');
    final remaining = item['remaining_cents'] as int;
    if (amount > remaining) {
      return _json(400, {
        'error': {
          'code': 'amount_exceeds_remaining',
          'message': '结算金额超过剩余应收：剩余 ${_yuan(remaining)} 元（$remaining 分），本次 ${_yuan(amount)} 元',
        },
        'extra': {'remaining_cents': remaining},
      });
    }
    String? txnId;
    if (body['txn_id'] != null) {
      final t = body['txn_id'];
      if (t is! String || t.trim().isEmpty) return _err(400, 'invalid_body', 'txn_id 必须为非空字符串');
      txnId = t.trim();
      Map<String, dynamic>? tx;
      for (final x in txns) {
        if (x['id'] == txnId) tx = x;
      }
      if (tx == null) return _err(404, 'txn_not_found', '关联的到账交易不存在');
      if (tx['type'] != 'income') return _err(400, 'txn_not_income', '仅收入方向的交易可关联报销到账');
    }
    final settledAt = (body['settled_at'] is String && (body['settled_at'] as String).trim().isNotEmpty)
        ? body['settled_at'] as String
        : '2026-12-20T04:00:00.000Z';
    _settleSeq++;
    final s = _settlement('settle-$_settleSeq', amount, txnId: txnId, settledAt: settledAt, reimbursementId: item['id'] as String);
    (item['settlements'] as List).add(s);
    item['settled_amount_cents'] = (item['settled_amount_cents'] as int) + amount;
    _fixAmounts(item);
    item['status'] = item['remaining_cents'] == 0 ? 'settled' : 'partial';
    item['updated_at'] = '2026-12-20T06:00:00.000Z';
    return _json(200, <String, dynamic>{...item, 'settlement': s});
  }

  http.Response _writeOff(Map<String, dynamic> item, Map<String, dynamic> body) {
    final status = item['status'];
    if (status == 'settled') return _err(409, 'reimbursement_settled', '报销单已结清，无可核销金额');
    if (status == 'written_off') return _err(409, 'reimbursement_written_off', '报销单已核销，无可核销金额');
    final remaining = item['remaining_cents'] as int;
    final amt = body['amount_cents'];
    if (amt != null) {
      if (amt is! int || amt <= 0) return _err(400, 'invalid_amount', 'amount_cents 必须大于 0（分）');
      if (amt != remaining) return _err(400, 'amount_must_equal_remaining', 'amount_cents 必须等于剩余应收（仅支持全额核销剩余）');
    }
    item['written_off_cents'] = (item['written_off_cents'] as int) + remaining;
    _fixAmounts(item);
    item['status'] = 'written_off';
    item['updated_at'] = '2026-12-20T06:00:00.000Z';
    return _json(200, <String, dynamic>{...item, 'idempotent': false});
  }
}

class _TestState extends AppState {
  _TestState({List<Map<String, dynamic>> txns = const [], String me = 'me'}) {
    currentMember = {'id': me, 'name': '测试成员'};
    transactions = List<Map<String, dynamic>>.from(txns);
  }

  final LifeOsApiClient _silent = LifeOsApiClient(
    baseUrl: 'http://127.0.0.1:9',
    apiKey: 'test-api-key',
  );

  // 页面若误走 fromState 的默认网络路径，会打到不可达的 127.0.0.1:9 并失败；测试统一注入 backend.client。
  @override
  LifeOsApiClient get client => _silent;
}

Future<void> _pumpList(WidgetTester tester, _TestState state, _Backend backend) async {
  tester.view.physicalSize = const Size(900, 1800);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  final service = FinanceService.fromState(state, client: backend.client);
  await tester.pumpWidget(MaterialApp(home: ReimbursementsPage(state: state, service: service)));
  await tester.pumpAndSettle();
}

Future<void> _openDetail(WidgetTester tester, String id) async {
  final card = find.byKey(ValueKey('reimb_item_$id'));
  await tester.ensureVisible(card);
  await tester.pumpAndSettle();
  await tester.tap(card);
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, String key) async {
  final f = find.byKey(Key(key));
  await tester.ensureVisible(f);
  await tester.pumpAndSettle();
  await tester.tap(f);
  await tester.pumpAndSettle();
}

Future<void> _enter(WidgetTester tester, String key, String text) async {
  final f = find.byKey(Key(key));
  await tester.ensureVisible(f);
  await tester.pumpAndSettle();
  await tester.enterText(f, text);
  await tester.pump();
}

String _text(WidgetTester tester, String key) => _anyText(tester, key);
String _sel(WidgetTester tester, String key) => tester.widget<SelectableText>(find.byKey(Key(key))).data!;
String _field(WidgetTester tester, String key) => tester.widget<TextField>(find.byKey(Key(key))).controller!.text;

/// 读取 key 所在控件或其子树内第一个 Text 的文本（key 可能落在 Padding/Container 包装上）。
String _anyText(WidgetTester tester, String key) {
  final f = find.byKey(Key(key));
  final w = tester.widget(f);
  if (w is Text) return w.data ?? w.textSpan!.toPlainText();
  return tester.widget<Text>(find.descendant(of: f, matching: find.byType(Text)).first).data!;
}

/// 在顶部汇总卡片处慢速下拉，触发 RefreshIndicator 的 onRefresh。
/// 注意：view 高度为 1800，RefreshIndicator 需要下拉超过 viewport*0.25*1.5≈654px 才会 arm。
Future<void> _pullToRefresh(WidgetTester tester) async {
  final start = tester.getTopLeft(find.byKey(const Key('reimb_summary'))) + const Offset(40, 24);
  final gesture = await tester.startGesture(start);
  await tester.pump(const Duration(milliseconds: 100));
  for (var i = 0; i < 10; i++) {
    await gesture.moveBy(const Offset(0, 80));
    await tester.pump(const Duration(milliseconds: 50));
  }
  await gesture.up();
  await tester.pump();
  await tester.pump(const Duration(seconds: 1));
  await tester.pump(const Duration(seconds: 1));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  /* ------------------------------------------------------------------------ */
  /* 1) 纯函数                                                                */
  /* ------------------------------------------------------------------------ */
  group('纯函数：元 ↔ 分、上限与两位小数校验', () {
    test('parseYuanToCents：正常输入按 (元*100).round 转分，避免浮点误差', () {
      expect(parseYuanToCents('123.45').cents, 12345);
      expect(parseYuanToCents(' 1.1 ').cents, 110);
      expect(parseYuanToCents('0.01').cents, 1);
      expect(parseYuanToCents('19.99').cents, 1999);
      expect(parseYuanToCents('0.29').cents, 29);
      expect(parseYuanToCents('1.15').cents, 115);
      expect(parseYuanToCents('12345').cents, 1234500);
      expect(parseYuanToCents('1000000000').cents, kMaxReimbursementCents);
      expect(parseYuanToCents('1000000000.00').cents, kMaxReimbursementCents);
      expect(parseYuanToCents('123.45').ok, isTrue);
      expect(parseYuanToCents('123.45').error, isNull);
    });

    test('parseYuanToCents：非法输入被拒绝且带中文内联提示（>0、两位小数、≤1e11 分）', () {
      String? err(String raw) {
        final r = parseYuanToCents(raw);
        expect(r.ok, isFalse, reason: '应拒绝：「$raw」');
        expect(r.cents, isNull, reason: '应拒绝：「$raw」');
        return r.error;
      }

      expect(err(''), '请输入金额');
      expect(err('   '), '请输入金额');
      expect(err('0'), '金额必须大于 0');
      expect(err('0.00'), '金额必须大于 0');
      expect(err('-1'), '金额必须大于 0');
      expect(err('-0.01'), '金额必须大于 0');
      expect(err('abc'), '金额格式不正确，请输入数字（如 12.50）');
      expect(err('1,000'), '金额格式不正确，请输入数字（如 12.50）');
      expect(err('12.'), '金额格式不正确，请输入数字（如 12.50）');
      expect(err('.5'), '金额格式不正确，请输入数字（如 12.50）');
      expect(err('1e3'), '金额格式不正确，请输入数字（如 12.50）');
      expect(err('12.34元'), '金额格式不正确，请输入数字（如 12.50）');
      expect(err('12.345'), '金额最多保留两位小数');
      expect(err('0.001'), '金额最多保留两位小数');
      expect(err('1000000000.01'), '金额超出上限（最多 10 亿元）');
      expect(err('1000000001'), '金额超出上限（最多 10 亿元）');
      expect(err('99999999999999999999'), '金额超出上限（最多 10 亿元）');
    });

    test('formatCents / formatYuan / centsToInput：千分位展示与输入回填', () {
      expect(formatCents(12345), '¥123.45');
      expect(formatCents(0), '¥0.00');
      expect(formatCents(5), '¥0.05');
      expect(formatCents(123456789), '¥1,234,567.89');
      expect(formatCents(100000000000), '¥1,000,000,000.00');
      expect(formatCents(-50), '-¥0.50');
      expect(formatYuan(123.45), '¥123.45');
      expect(formatYuan(0.29), '¥0.29');
      expect(centsToInput(12345), '123.45');
      expect(centsToInput(50), '0.50');
      expect(centsToInput(100), '1.00');
      expect(centsToInput(50000), '500.00');
    });

    test('parseYmd 严格校验日期；formatYmd 补零', () {
      expect(parseYmd('2026-11-20'), DateTime(2026, 11, 20));
      expect(parseYmd('2024-02-29'), DateTime(2024, 2, 29));
      expect(parseYmd('2026-02-29'), isNull);
      expect(parseYmd('2026-02-30'), isNull);
      expect(parseYmd('2026-13-01'), isNull);
      expect(parseYmd('2026-00-10'), isNull);
      expect(parseYmd('2026/11/20'), isNull);
      expect(parseYmd('2026-1-2'), isNull);
      expect(parseYmd(''), isNull);
      expect(parseYmd(null), isNull);
      expect(formatYmd(DateTime(2026, 1, 2)), '2026-01-02');
      expect(isReimbOverdue(Reimbursement.fromJson(_view(id: 'x', status: 'open', dueDate: '2026-12-19')), now: DateTime(2026, 12, 20, 23, 59)), isTrue);
      expect(isReimbOverdue(Reimbursement.fromJson(_view(id: 'x', status: 'open', dueDate: '2026-12-20')), now: DateTime(2026, 12, 20, 0, 1)), isFalse);
      expect(isReimbOverdue(Reimbursement.fromJson(_view(id: 'x', status: 'settled', dueDate: '2026-12-19', settledCents: 12345)), now: DateTime(2026, 12, 20)), isFalse);
      expect(isReimbOverdue(Reimbursement.fromJson(_view(id: 'x', status: 'open', dueDate: null)), now: DateTime(2026, 12, 20)), isFalse);
    });
  });

  /* ------------------------------------------------------------------------ */
  /* 2) 服务层契约                                                            */
  /* ------------------------------------------------------------------------ */
  group('FinanceService 契约', () {
    test('fromState + list：带 X-API-Key 与 status 参数，解析 items / summary / receivables', () async {
      final backend = _Backend(seed: [
        _view(
          id: 'r1',
          title: '差旅垫付',
          expectedCents: 50000,
          settledCents: 20000,
          status: 'partial',
          dueDate: '2099-12-31',
          note: '团建餐费',
          settlements: [_settlement('s1', 20000, txnId: 'inc-1')],
        ),
      ]);
      final svc = FinanceService.fromState(_TestState(), client: backend.client);
      final res = await svc.list(status: 'open');

      expect(backend.requests, hasLength(1));
      final req = backend.requests.single;
      expect(req.method, 'GET');
      expect(req.path, '/api/reimbursements');
      expect(req.url.queryParameters['status'], 'open');
      expect(req.url.queryParameters.containsKey('include_deleted'), isFalse);
      expect(req.headers['X-API-Key'], 'test-api-key');
      expect(
        req.headers.entries.any((e) => e.key.toLowerCase() == 'accept' && e.value.contains('application/json')),
        isTrue,
      );

      expect(res.count, 1);
      expect(res.items, hasLength(1));
      final r = res.items.single;
      expect(r.id, 'r1');
      expect(r.title, '差旅垫付');
      expect(r.status, 'partial');
      expect(r.expectedAmountCents, 50000);
      expect(r.settledAmountCents, 20000);
      expect(r.writtenOffCents, 0);
      expect(r.remainingCents, 30000);
      expect(r.remainingAmount, 300.0);
      expect(r.isActive, isTrue);
      expect(r.settlements, hasLength(1));
      expect(r.settlements.single.txnId, 'inc-1');
      expect(r.settlements.single.amountCents, 20000);
      expect(res.summary.all, 1);
      expect(res.summary.open, 0);
      expect(res.summary.partial, 1);
      expect(res.summary.pendingCount, 1);
      expect(res.summary.outstanding, 1);
      expect(res.summary.receivableTotalCents, 30000);
      expect(res.summary.receivableTotal, 300.0);
      expect(res.receivables.receivableTotalCents, 30000);
    });

    test('list：缺省 status=all，展示时 status=all 显式透传；空列表返回空 summary', () async {
      final backend = _Backend();
      final svc = FinanceService.fromState(_TestState(), client: backend.client);
      final res = await svc.list();
      expect(backend.requests.single.url.queryParameters['status'], 'all');
      expect(res.items, isEmpty);
      expect(res.count, 0);
      expect(res.summary.all, 0);
      expect(res.summary.open, 0);
      expect(res.summary.partial, 0);
      expect(res.summary.settled, 0);
      expect(res.summary.writtenOff, 0);
      expect(res.summary.outstanding, 0);
      expect(res.summary.receivableTotalCents, 0);
    });

    test('非 2xx：{error:{code,message}} 包络 → FinanceApiException；has_settlements 固定友好文案', () async {
      final client = MockClient((request) async => _json(409, {
            'error': {'code': 'reimbursement_has_settlements', 'message': '该报销单已有结算记录，不能删除（如仅需放弃剩余应收请使用核销）'},
          }));
      final svc = FinanceService.fromState(_TestState(), client: client);
      await expectLater(
        svc.remove('r1'),
        throwsA(isA<FinanceApiException>()
            .having((e) => e.code, 'code', 'reimbursement_has_settlements')
            .having((e) => e.statusCode, 'statusCode', 409)
            .having((e) => e.isConflict, 'isConflict', true)
            .having((e) => e.message, 'message', contains('已有结算记录'))),
      );
      // 不管服务端 message 写得多长，删除冲突统一映射为产品指定文案。
      expect(financeErrorText(FinanceApiException('reimbursement_has_settlements', '服务端任意文案', statusCode: 409)), '已有到账记录，请改为核销剩余');
    });

    test('旧式 {error:"code",message} 包络也能解析；400 金额超剩余保留服务端原文', () async {
      final client = MockClient((request) async => _json(400, {
            'error': 'amount_exceeds_remaining',
            'message': '结算金额超过剩余应收：剩余 1.00 元（100 分），本次 2.00 元',
          }));
      final svc = FinanceService.fromState(_TestState(), client: client);
      try {
        await svc.settle('r1', amountCents: 200);
        fail('应当抛出 FinanceApiException');
      } on FinanceApiException catch (e) {
        expect(e.statusCode, 400);
        expect(e.code, 'amount_exceeds_remaining');
        expect(e.isBadRequest, isTrue);
        expect(e.message, '结算金额超过剩余应收：剩余 1.00 元（100 分），本次 2.00 元');
        expect(financeErrorText(e), '结算金额超过剩余应收：剩余 1.00 元（100 分），本次 2.00 元');
      }
    });

    test('网络异常/超时 → FinanceApiException(code: network_error)，不向上抛原始异常', () async {
      final client = MockClient((request) async => throw http.ClientException('connection refused'));
      final svc = FinanceService.fromState(_TestState(), client: client);
      try {
        await svc.list();
        fail('应当抛出 FinanceApiException');
      } on FinanceApiException catch (e) {
        expect(e.code, 'network_error');
        expect(financeErrorText(e, fallback: '加载失败，请稍后重试'), isNotEmpty);
      }
    });
  });

  /* ------------------------------------------------------------------------ */
  /* 3) 列表页                                                                */
  /* ------------------------------------------------------------------------ */
  group('列表页：汇总 / 卡片 / 状态筛选 / 下拉刷新 / 空态 / 错误重试', () {
    testWidgets('列表渲染：待报销应收总额与各状态笔数、卡片字段、状态徽标、逾期提示、备注与进度', (tester) async {
      final backend = _Backend(seed: [
        _view(id: 'r1', title: '差旅垫付', expectedCents: 12345, dueDate: '2020-01-01', note: '团建餐费', counterparty: '公司财务部'),
        _view(
          id: 'r2',
          title: '团建餐费',
          status: 'partial',
          expectedCents: 50000,
          settledCents: 20000,
          dueDate: '2099-12-31',
          counterparty: '行政部',
          note: '部门聚餐',
          settlements: [_settlement('s-old', 20000, txnId: 'inc-old', reimbursementId: 'r2')],
        ),
        _view(
          id: 'r3',
          title: '打车报销',
          status: 'settled',
          expectedCents: 8000,
          settledCents: 8000,
          dueDate: '2020-01-01',
          settlements: [_settlement('s-r3', 8000, reimbursementId: 'r3')],
        ),
        _view(id: 'r4', title: '团建超支自付', status: 'written_off', expectedCents: 3000, writtenOffCents: 3000, note: '个人承担'),
      ]);
      await _pumpList(tester, _TestState(), backend);

      // 首次加载：GET /api/reimbursements?status=all，带 X-API-Key。
      expect(backend.requests, hasLength(1));
      final first = backend.requests.first;
      expect(first.method, 'GET');
      expect(first.path, '/api/reimbursements');
      expect(first.url.queryParameters['status'], 'all');
      expect(first.headers['X-API-Key'], 'test-api-key');

      // 顶部区域
      expect(find.text('报销 / 垫付'), findsOneWidget);
      expect(find.byKey(const Key('reimb_summary')), findsOneWidget);
      expect(_text(tester, 'reimb_receivable_total'), '¥423.45'); // 123.45 + 300.00（只算待报销/部分到账的剩余）
      expect(_text(tester, 'reimb_count_all'), '4');
      expect(_text(tester, 'reimb_count_pending'), '2'); // open + partial
      expect(_text(tester, 'reimb_count_settled'), '1');
      expect(_text(tester, 'reimb_count_written_off'), '1');

      // 浮动按钮「新建报销」
      expect(find.byKey(const Key('reimb_add')), findsOneWidget);
      expect(find.text('新建报销'), findsOneWidget);

      for (final id in const ['r1', 'r2', 'r3', 'r4']) {
        expect(find.byKey(ValueKey('reimb_item_$id')), findsOneWidget, reason: '应渲染卡片 $id');
      }

      // r1：待报销 + 逾期 + 备注 + 对方
      expect(_text(tester, 'reimb_remaining_r1'), '¥123.45');
      expect(find.descendant(of: find.byKey(const ValueKey('reimb_badge_r1')), matching: find.text('待报销')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const ValueKey('reimb_item_r1')), matching: find.text('差旅垫付')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const ValueKey('reimb_item_r1')), matching: find.text('公司财务部')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const ValueKey('reimb_item_r1')), matching: find.text('到期 2020-01-01')), findsOneWidget);
      expect(find.byKey(const ValueKey('reimb_overdue_r1')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const ValueKey('reimb_overdue_r1')), matching: find.text('已逾期')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const ValueKey('reimb_item_r1')), matching: find.text('团建餐费')), findsOneWidget);

      // r2：部分到账，进度 40%
      expect(_text(tester, 'reimb_remaining_r2'), '¥300.00');
      expect(find.descendant(of: find.byKey(const ValueKey('reimb_badge_r2')), matching: find.text('部分到账')), findsOneWidget);
      expect(_text(tester, 'reimb_settled_r2'), '已到账 ¥200.00');
      expect(find.descendant(of: find.byKey(const ValueKey('reimb_item_r2')), matching: find.textContaining('进度 40%')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const ValueKey('reimb_item_r2')), matching: find.text('到期 2099-12-31')), findsOneWidget);
      expect(find.byKey(const ValueKey('reimb_overdue_r2')), findsNothing);

      // r3：已结清（不再提示逾期、不显示已核销）
      expect(_text(tester, 'reimb_remaining_r3'), '¥0.00');
      expect(find.descendant(of: find.byKey(const ValueKey('reimb_badge_r3')), matching: find.text('已结清')), findsOneWidget);
      expect(_text(tester, 'reimb_settled_r3'), '已到账 ¥80.00');
      expect(find.byKey(const ValueKey('reimb_overdue_r3')), findsNothing);
      expect(find.byKey(const ValueKey('reimb_written_off_r3')), findsNothing);

      // r4：已核销
      expect(_text(tester, 'reimb_remaining_r4'), '¥0.00');
      expect(find.descendant(of: find.byKey(const ValueKey('reimb_badge_r4')), matching: find.text('已核销')), findsOneWidget);
      expect(_text(tester, 'reimb_written_off_r4'), '已核销 ¥30.00');
      expect(find.descendant(of: find.byKey(const ValueKey('reimb_item_r4')), matching: find.text('个人承担')), findsOneWidget);

      // 只读加载，没有额外写请求
      expect(backend._writes, isEmpty);
    });

    testWidgets('状态筛选：点 chips 重新请求对应 status，只展示对应单据，汇总仍为全局口径', (tester) async {
      final backend = _Backend(seed: [
        _view(id: 'r1', title: '待报销单', expectedCents: 10000),
        _view(id: 'r2', title: '部分到账单', status: 'partial', expectedCents: 5000, settledCents: 2000, settlements: [_settlement('s2', 2000, reimbursementId: 'r2')]),
        _view(id: 'r3', title: '已结清单', status: 'settled', expectedCents: 8000, settledCents: 8000, settlements: [_settlement('s3', 8000, reimbursementId: 'r3')]),
        _view(id: 'r4', title: '已核销单', status: 'written_off', expectedCents: 3000, writtenOffCents: 3000),
      ]);
      await _pumpList(tester, _TestState(), backend);

      expect(find.byKey(const ValueKey('reimb_item_r1')), findsOneWidget);
      expect(find.byKey(const ValueKey('reimb_item_r4')), findsOneWidget);
      expect(_text(tester, 'reimb_receivable_total'), '¥130.00'); // 100 + 30

      Future<void> expectSelected(String value) async {
        // 当前选中的 chip 高亮；其余未选中。
        for (final v in const ['all', 'open', 'settled', 'written_off']) {
          final chip = tester.widget<ChoiceChip>(find.byKey(Key('reimb_status_$v')));
          expect(chip.selected, v == value, reason: 'chip $v selected');
        }
      }

      await expectSelected('all');

      // 待报销 = open + partial：请求 status=open，返回 r1 + r2
      await _tap(tester, 'reimb_status_open');
      expect(backend.requests.last.url.queryParameters['status'], 'open');
      expect(backend.requests, hasLength(2));
      expect(find.byKey(const ValueKey('reimb_item_r1')), findsOneWidget);
      expect(find.byKey(const ValueKey('reimb_item_r2')), findsOneWidget);
      expect(find.byKey(const ValueKey('reimb_item_r3')), findsNothing);
      expect(find.byKey(const ValueKey('reimb_item_r4')), findsNothing);
      await expectSelected('open');
      // 汇总仍按服务端全局 summary 展示，不随筛选变化。
      expect(_text(tester, 'reimb_receivable_total'), '¥130.00');
      expect(_text(tester, 'reimb_count_all'), '4');
      expect(_text(tester, 'reimb_count_pending'), '2');

      // 已结清
      await _tap(tester, 'reimb_status_settled');
      expect(backend.requests.last.url.queryParameters['status'], 'settled');
      expect(find.byKey(const ValueKey('reimb_item_r3')), findsOneWidget);
      expect(find.byKey(const ValueKey('reimb_item_r1')), findsNothing);
      expect(find.byKey(const ValueKey('reimb_item_r2')), findsNothing);
      expect(find.byKey(const ValueKey('reimb_item_r4')), findsNothing);
      await expectSelected('settled');

      // 已核销
      await _tap(tester, 'reimb_status_written_off');
      expect(backend.requests.last.url.queryParameters['status'], 'written_off');
      expect(find.byKey(const ValueKey('reimb_item_r4')), findsOneWidget);
      expect(find.byKey(const ValueKey('reimb_item_r1')), findsNothing);
      expect(find.byKey(const ValueKey('reimb_item_r3')), findsNothing);
      await expectSelected('written_off');

      // 切回全部
      await _tap(tester, 'reimb_status_all');
      expect(backend.requests.last.url.queryParameters['status'], 'all');
      expect(backend.requests, hasLength(5));
      for (final id in const ['r1', 'r2', 'r3', 'r4']) {
        expect(find.byKey(ValueKey('reimb_item_$id')), findsOneWidget);
      }
      await expectSelected('all');
      expect(backend._writes, isEmpty);
    });

    testWidgets('下拉刷新：重新 GET 列表并展示新数据，汇总同步更新', (tester) async {
      final backend = _Backend(seed: [
        _view(id: 'r1', title: '差旅垫付', expectedCents: 10000),
      ]);
      await _pumpList(tester, _TestState(), backend);
      expect(find.byKey(const ValueKey('reimb_item_r2')), findsNothing);
      expect(_text(tester, 'reimb_receivable_total'), '¥100.00');

      // 服务端新增一张单据后下拉刷新
      backend.items['r2'] = _view(id: 'r2', title: '团建餐费', expectedCents: 23456, counterparty: '行政部');
      await _pullToRefresh(tester);

      expect(backend.requests.where((r) => r.method == 'GET'), hasLength(2));
      expect(backend.requests.last.url.queryParameters['status'], 'all');
      expect(find.byKey(const ValueKey('reimb_item_r2')), findsOneWidget);
      expect(_text(tester, 'reimb_receivable_total'), '¥334.56'); // 100.00 + 234.56
      expect(_text(tester, 'reimb_count_all'), '2');
    });

    testWidgets('空态：列表为空时展示「还没有报销单」，汇总为 ¥0.00，仍可新建', (tester) async {
      final backend = _Backend();
      await _pumpList(tester, _TestState(), backend);

      expect(find.byKey(const Key('reimb_empty')), findsOneWidget);
      expect(find.text('还没有报销单'), findsOneWidget);
      expect(_text(tester, 'reimb_receivable_total'), '¥0.00');
      expect(_text(tester, 'reimb_count_all'), '0');
      expect(_text(tester, 'reimb_count_pending'), '0');
      expect(_text(tester, 'reimb_count_settled'), '0');
      expect(_text(tester, 'reimb_count_written_off'), '0');
      expect(find.byKey(const Key('reimb_add')), findsOneWidget);
      expect(find.byKey(const Key('reimb_retry')), findsNothing);
      expect(find.byKey(const Key('reimb_error')), findsNothing);
      expect(backend.requests, hasLength(1));
    });

    testWidgets('错误态与重试：首次 500 展示错误与重试按钮，点重试后恢复列表', (tester) async {
      final backend = _Backend(seed: [
        _view(id: 'r1', title: '差旅垫付', expectedCents: 12345),
      ]);
      var fail = true;
      backend.intercept = (req) async {
        if (fail) {
          fail = false;
          return _json(500, {
            'error': {'code': 'internal_error', 'message': '服务器开小差了，请稍后重试'},
          });
        }
        return null;
      };
      await _pumpList(tester, _TestState(), backend);

      expect(find.text('加载失败'), findsOneWidget);
      expect(find.byKey(const Key('reimb_error')), findsOneWidget);
      expect(_text(tester, 'reimb_error'), '服务器开小差了，请稍后重试');
      expect(find.byKey(const Key('reimb_retry')), findsOneWidget);
      expect(find.byKey(const Key('reimb_empty')), findsNothing);
      expect(find.byKey(const ValueKey('reimb_item_r1')), findsNothing);
      expect(backend.requests, hasLength(1));

      await _tap(tester, 'reimb_retry');
      expect(backend.requests, hasLength(2));
      expect(backend.requests.last.url.queryParameters['status'], 'all');
      expect(find.byKey(const Key('reimb_error')), findsNothing);
      expect(find.byKey(const Key('reimb_retry')), findsNothing);
      expect(find.byKey(const ValueKey('reimb_item_r1')), findsOneWidget);
      expect(_text(tester, 'reimb_receivable_total'), '¥123.45');
    });

    testWidgets('有数据时刷新失败：保留旧列表并展示内联错误横幅，可重试', (tester) async {
      final backend = _Backend(seed: [
        _view(id: 'r1', title: '差旅垫付', expectedCents: 12345),
      ]);
      await _pumpList(tester, _TestState(), backend);
      expect(find.byKey(const ValueKey('reimb_item_r1')), findsOneWidget);

      backend.intercept = (req) async => _err(503, 'service_unavailable', '服务暂时不可用，请稍后重试');
      await _pullToRefresh(tester);

      // 旧列表仍在，横幅提示错误（占位为空态/错误页都没把内容顶掉）
      expect(find.byKey(const ValueKey('reimb_item_r1')), findsOneWidget);
      expect(find.byKey(const Key('reimb_error')), findsOneWidget);
      expect(_text(tester, 'reimb_error'), '服务暂时不可用，请稍后重试');

      backend.intercept = null;
      backend.items['r2'] = _view(id: 'r2', title: '团建餐费', expectedCents: 5000);
      await _tap(tester, 'reimb_retry');
      expect(find.byKey(const Key('reimb_error')), findsNothing);
      expect(find.byKey(const ValueKey('reimb_item_r1')), findsOneWidget);
      expect(find.byKey(const ValueKey('reimb_item_r2')), findsOneWidget);
    });
  });

  /* ------------------------------------------------------------------------ */
  /* 4) 新建报销                                                              */
  /* ------------------------------------------------------------------------ */
  group('新建报销', () {
    testWidgets('校验非法金额/空标题内联提示且不发请求；修正后 123.45 → 12345，含对方/到期日/备注/来源交易，成功后刷新列表 + SnackBar', (tester) async {
      final txns = <Map<String, dynamic>>[
        _tx(id: 'tx1', type: 'expense', amount: 88.0, category: '交通', owner: 'me'),
        _tx(id: 'tx-pending', type: 'expense', amount: 66.0, category: '餐饮', owner: 'me', confirm: 'pending'),
        _tx(id: 'tx-other', type: 'expense', amount: 44.0, category: '购物', owner: 'other'),
        _tx(id: 'tx-deleted', type: 'expense', amount: 33.0, category: '娱乐', owner: 'me', deletedAt: '2026-11-03T00:00:00.000Z'),
        _tx(id: 'tx-income', type: 'income', amount: 500.0, category: '工资', owner: 'me'),
      ];
      final backend = _Backend(txns: txns);
      final state = _TestState(txns: txns);
      await _pumpList(tester, state, backend);
      expect(find.text('还没有报销单'), findsOneWidget);

      await _tap(tester, 'reimb_add');
      expect(find.text('新建报销'), findsOneWidget);
      expect(find.byKey(const Key('reimb_form_submit')), findsOneWidget);
      // 页面加载不额外发写请求
      expect(backend._writes, isEmpty);

      // —— 关联垫付交易下拉：只列本人 + 已确认 + 未删除 + 支出 ——
      await tester.tap(find.byKey(const Key('reimb_form_source_txn')));
      await tester.pumpAndSettle();
      expect(find.text('交通 · ¥88.00 · 2026-11-02'), findsOneWidget);
      expect(find.textContaining('餐饮'), findsNothing, reason: '未确认的支出不应出现');
      expect(find.textContaining('购物'), findsNothing, reason: '他人的支出不应出现');
      expect(find.textContaining('娱乐'), findsNothing, reason: '已删除的支出不应出现');
      expect(find.textContaining('工资'), findsNothing, reason: '收入交易不应出现在垫付支出来源里');
      await tester.tap(find.text('交通 · ¥88.00 · 2026-11-02').last);
      await tester.pumpAndSettle();
      // 选中来源后自动带入金额
      expect(_field(tester, 'reimb_form_amount'), '88.00');

      // —— 非法输入：全部内联提示且不发任何请求 ——
      await _enter(tester, 'reimb_form_title', '   ');
      await _enter(tester, 'reimb_form_amount', '');
      await _tap(tester, 'reimb_form_submit');
      expect(find.byKey(const Key('reimb_form_title_error')), findsOneWidget);
      expect(_text(tester, 'reimb_form_title_error'), '请填写报销标题');
      expect(_text(tester, 'reimb_form_amount_error'), '请输入金额');
      expect(backend.requests.where((r) => r.method != 'GET'), isEmpty);

      await _enter(tester, 'reimb_form_title', '客户拜访垫付');
      for (final bad in <String, String>{
        'abc': '金额格式不正确，请输入数字（如 12.50）',
        '12.345': '金额最多保留两位小数',
        '0': '金额必须大于 0',
        '-5': '金额必须大于 0',
        '1000000000.01': '金额超出上限（最多 10 亿元）',
      }.entries) {
        await _enter(tester, 'reimb_form_amount', bad.key);
        await _tap(tester, 'reimb_form_submit');
        expect(find.byKey(const Key('reimb_form_amount_error')), findsOneWidget, reason: '「${bad.key}」应有内联错误');
        expect(_text(tester, 'reimb_form_amount_error'), bad.value, reason: '「${bad.key}」的错误文案');
        expect(
          backend.requests.where((r) => r.method != 'GET'),
          isEmpty,
          reason: '「${bad.key}」校验失败不得发写请求',
        );
        expect(find.text('新建报销'), findsOneWidget, reason: '校验失败不应离开表单');
      }
      // 修正金额后错误提示消失
      await _enter(tester, 'reimb_form_amount', '123.45');
      expect(find.byKey(const Key('reimb_form_amount_error')), findsNothing);

      // —— 其余字段：对方、备注、到期日（日期选择器） ——
      await _enter(tester, 'reimb_form_counterparty', '远大科技');
      await _enter(tester, 'reimb_form_note', '高铁票+打车');
      await _tap(tester, 'reimb_form_due_date');
      expect(find.byType(DatePickerDialog), findsOneWidget);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      final today = _ymd(DateTime.now());
      expect(find.descendant(of: find.byKey(const Key('reimb_form_due_date')), matching: find.text(today)), findsOneWidget);

      // —— 提交 ——
      await _tap(tester, 'reimb_form_submit');
      final creates = backend.requests.where((r) => r.method == 'POST').toList();
      expect(creates, hasLength(1));
      final req = creates.single;
      expect(req.path, '/api/reimbursements');
      final body = req.json;
      expect(body['title'], '客户拜访垫付');
      expect(body['expected_amount_cents'], 12345, reason: '123.45 元必须转成 12345 分');
      expect(body['expected_amount_cents'], isA<int>());
      expect(body['counterparty'], '远大科技');
      expect(body['note'], '高铁票+打车');
      expect(body['due_date'], today);
      expect(body['source_txn_id'], 'tx1');
      expect(body.containsKey('expected_amount'), isFalse, reason: '请求只传分，不传元派生字段');

      // 成功后返回列表：刷新（GET）+ 新卡片 + SnackBar
      expect(find.byKey(const Key('reimb_form_title')), findsNothing, reason: '表单已关闭返回列表');
      expect(find.text('新建报销'), findsOneWidget, reason: '列表页浮动按钮恢复可见');
      expect(find.text('报销 / 垫付'), findsOneWidget);
      expect(backend.requests.last.method, 'GET');
      expect(backend.requests.last.url.queryParameters['status'], 'all');
      expect(find.byKey(const ValueKey('reimb_item_r-new-1')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const ValueKey('reimb_item_r-new-1')), matching: find.text('客户拜访垫付')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const ValueKey('reimb_item_r-new-1')), matching: find.text('远大科技')), findsOneWidget);
      expect(_text(tester, 'reimb_remaining_r-new-1'), '¥123.45');
      expect(find.textContaining('已新建报销单'), findsOneWidget);
      expect(find.textContaining('客户拜访垫付'), findsWidgets);
      expect(_text(tester, 'reimb_receivable_total'), '¥123.45');
      expect(_text(tester, 'reimb_count_all'), '1');
      expect(_text(tester, 'reimb_count_pending'), '1');
      expect(find.text('还没有报销单'), findsNothing);

      // 后端实际存的是分；列表 view 派生元字段正确
      final stored = backend.items['r-new-1']!;
      expect(stored['expected_amount_cents'], 12345);
      expect(stored['expected_amount'], 123.45);
      expect(stored['remaining_cents'], 12345);
      expect(stored['status'], 'open');
      expect((stored['source_txn'] as Map)['id'], 'tx1');
    });

    testWidgets('新建时不选来源交易/对方/到期日/备注：可选字段不传，只传 title 与 expected_amount_cents', (tester) async {
      final backend = _Backend();
      await _pumpList(tester, _TestState(), backend);
      await _tap(tester, 'reimb_add');
      // 没有可选交易时给出提示
      expect(find.text('暂无可关联的本人已确认支出交易'), findsOneWidget);
      await _enter(tester, 'reimb_form_title', '零星垫付');
      await _enter(tester, 'reimb_form_amount', '0.29');
      await _tap(tester, 'reimb_form_submit');

      final creates = backend.requests.where((r) => r.method == 'POST').toList();
      expect(creates, hasLength(1));
      final body = creates.single.json;
      expect(body['title'], '零星垫付');
      expect(body['expected_amount_cents'], 29);
      expect(body.containsKey('source_txn_id'), isFalse);
      expect(body.containsKey('counterparty'), isFalse);
      expect(body.containsKey('due_date'), isFalse);
      expect(body.containsKey('note'), isFalse);
      expect(find.byKey(const ValueKey('reimb_item_r-new-1')), findsOneWidget);
      expect(_text(tester, 'reimb_remaining_r-new-1'), '¥0.29');
    });

    testWidgets('新建提交失败（服务端 400）：停留在表单并展示服务端 message，不崩溃', (tester) async {
      final backend = _Backend();
      backend.intercept = (req) async {
        if (req.method == 'POST') return _err(400, 'invalid_amount', '预计金额必须大于 0（分）');
        return null;
      };
      await _pumpList(tester, _TestState(), backend);
      await _tap(tester, 'reimb_add');
      await _enter(tester, 'reimb_form_title', '差旅垫付');
      await _enter(tester, 'reimb_form_amount', '100');
      await _tap(tester, 'reimb_form_submit');

      expect(find.text('新建报销'), findsOneWidget, reason: '失败后仍停留在表单');
      expect(find.byKey(const Key('reimb_form_error')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('reimb_form_error')), matching: find.text('预计金额必须大于 0（分）')), findsOneWidget);
      expect(backend.items, isEmpty);
      // 提交按钮恢复可用，可再次提交
      final btn = tester.widget<FilledButton>(find.byKey(const Key('reimb_form_submit')));
      expect(btn.onPressed, isNotNull);
    });
  });

  /* ------------------------------------------------------------------------ */
  /* 5) 详情 + 记到账                                                          */
  /* ------------------------------------------------------------------------ */
  group('详情与记到账', () {
    testWidgets('详情展示全部字段与来源交易摘要、空到账记录；记到账默认剩余与今日，收入交易下拉过滤，body 断言 amount_cents / txn_id / settled_at，部分到账 → 已结清', (tester) async {
      final txns = <Map<String, dynamic>>[
        _tx(id: 'inc1', type: 'income', amount: 200.0, category: '报销', owner: 'me'),
        _tx(id: 'inc-other', type: 'income', amount: 300.0, category: '兼职', owner: 'other'),
        _tx(id: 'inc-pending', type: 'income', amount: 400.0, category: '红包', owner: 'me', confirm: 'pending'),
        _tx(id: 'exp1', type: 'expense', amount: 88.0, category: '交通', owner: 'me'),
      ];
      final sourceTxn = <String, dynamic>{
        ...txns[3],
        'type': 'expense',
        'counterparty': '滴滴出行',
        'amount': 500.0,
        'category': '差旅',
        'note': '差旅-备注',
      };
      final backend = _Backend(
        txns: txns,
        seed: [
          _view(
            id: 'r1',
            title: '差旅垫付',
            expectedCents: 50000,
            counterparty: '公司财务部',
            dueDate: '2099-12-31',
            note: '北京出差往返高铁',
            sourceTxnId: 'exp1',
            sourceTxn: sourceTxn,
          ),
        ],
      );
      final state = _TestState(txns: txns);
      await _pumpList(tester, state, backend);
      await _openDetail(tester, 'r1');

      // —— 详情字段 ——
      expect(find.text('报销详情'), findsOneWidget);
      expect(_text(tester, 'reimb_detail_title'), '差旅垫付');
      expect(find.descendant(of: find.byKey(const Key('reimb_detail_badge')), matching: find.text('待报销')), findsOneWidget);
      expect(_text(tester, 'reimb_detail_remaining'), '¥500.00');
      expect(_text(tester, 'reimb_detail_expected'), '¥500.00');
      expect(_text(tester, 'reimb_detail_settled'), '¥0.00');
      expect(_text(tester, 'reimb_detail_written_off'), '¥0.00');
      expect(_sel(tester, 'reimb_detail_counterparty'), '公司财务部');
      expect(_sel(tester, 'reimb_detail_due'), '2099-12-31');
      expect(_sel(tester, 'reimb_detail_status'), '待报销');
      expect(_sel(tester, 'reimb_detail_note'), '北京出差往返高铁');
      expect(_sel(tester, 'reimb_detail_id'), 'r1');
      expect(_sel(tester, 'reimb_detail_created_at'), isNotEmpty);
      expect(_sel(tester, 'reimb_detail_updated_at'), isNotEmpty);
      expect(_sel(tester, 'reimb_detail_attachment'), '无');

      // 来源交易摘要：分类、金额、对方、备注
      expect(find.byKey(const Key('reimb_detail_source')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('reimb_detail_source')), matching: find.text('差旅')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('reimb_detail_source')), matching: find.text('¥500.00')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('reimb_detail_source')), matching: find.textContaining('滴滴出行')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('reimb_detail_source')), matching: find.textContaining('差旅-备注')), findsOneWidget);

      // 到账记录空态
      expect(find.byKey(const Key('reimb_detail_settlements')), findsOneWidget);
      expect(_text(tester, 'reimb_settlement_count'), '0 笔');
      expect(find.byKey(const Key('reimb_settlements_empty')), findsOneWidget);
      expect(find.text('还没有到账记录'), findsOneWidget);

      // 操作按钮齐全且可用
      for (final k in const ['reimb_settle', 'reimb_writeoff', 'reimb_edit', 'reimb_delete']) {
        expect(find.byKey(Key(k)), findsOneWidget, reason: '按钮 $k 应存在');
      }
      expect(tester.widget<FilledButton>(find.byKey(const Key('reimb_settle'))).onPressed, isNotNull);
      expect(tester.widget<OutlinedButton>(find.byKey(const Key('reimb_writeoff'))).onPressed, isNotNull);

      // —— 打开「记到账」底部表单 ——
      await _tap(tester, 'reimb_settle');
      expect(find.byKey(const Key('reimb_settle_sheet')), findsOneWidget);
      expect(_text(tester, 'reimb_settle_hint'), '差旅垫付 · 剩余应收 ¥500.00');
      expect(_field(tester, 'reimb_settle_amount'), '500.00', reason: '金额默认剩余全额（元）');
      expect(_field(tester, 'reimb_settle_date'), _ymd(DateTime.now()), reason: '日期默认今天');

      // 收入交易下拉：只列本人 + 已确认 + 收入
      await tester.tap(find.byKey(const Key('reimb_settle_txn')));
      await tester.pumpAndSettle();
      final incomeLabel = '收入 · 报销 · ¥200.00 · 2026-11-02';
      expect(find.text(incomeLabel), findsOneWidget);
      expect(find.textContaining('兼职'), findsNothing, reason: '他人的收入不应出现');
      expect(find.textContaining('红包'), findsNothing, reason: '未确认的收入不应出现');
      expect(find.textContaining('交通'), findsNothing, reason: '支出不应出现在到账收入下拉里');
      await tester.tap(find.text(incomeLabel).last);
      await tester.pumpAndSettle();

      await _enter(tester, 'reimb_settle_amount', '200.00');
      await _enter(tester, 'reimb_settle_date', '2026-11-20');
      await _tap(tester, 'reimb_settle_submit');

      // —— 请求断言：amount_cents / txn_id / settled_at ——
      expect(backend.settlePosts, hasLength(1));
      final req1 = backend.settlePosts.single;
      expect(req1.path, '/api/reimbursements/r1/settle');
      final body1 = req1.json;
      expect(body1['amount_cents'], 20000);
      expect(body1['amount_cents'], isA<int>());
      expect(body1['txn_id'], 'inc1');
      expect(body1['settled_at'], isA<String>());
      final settledAt = DateTime.parse(body1['settled_at'] as String).toLocal();
      expect(_ymd(settledAt), '2026-11-20');
      expect((body1['settled_at'] as String).endsWith('Z'), isTrue, reason: 'settled_at 以 UTC ISO 发送');
      expect(body1.containsKey('amount'), isFalse);

      // —— 部分到账后的详情 ——
      expect(find.byKey(const Key('reimb_settle_sheet')), findsNothing, reason: '成功后关闭底部表单');
      expect(find.descendant(of: find.byKey(const Key('reimb_detail_badge')), matching: find.text('部分到账')), findsOneWidget);
      expect(_text(tester, 'reimb_detail_remaining'), '¥300.00');
      expect(_text(tester, 'reimb_detail_settled'), '¥200.00');
      expect(_text(tester, 'reimb_detail_expected'), '¥500.00');
      expect(_text(tester, 'reimb_detail_written_off'), '¥0.00');
      expect(_text(tester, 'reimb_settlement_count'), '1 笔');
      expect(find.byKey(const Key('reimb_settlements_empty')), findsNothing);
      final row1 = find.byKey(const ValueKey('reimb_settlement_settle-1'));
      expect(row1, findsOneWidget);
      expect(find.descendant(of: row1, matching: find.text('+¥200.00')), findsOneWidget);
      expect(find.descendant(of: row1, matching: find.text('关联到账交易：报销 · ¥200.00 · 2026-11-02')), findsOneWidget);
      expect(find.descendant(of: row1, matching: find.textContaining('2026-11-20')), findsOneWidget);
      expect(find.text('已记录到账 ¥200.00'), findsOneWidget);
      // 后端状态：partial、settled=20000、settlements 1 条
      final stored = backend.items['r1']!;
      expect(stored['status'], 'partial');
      expect(stored['settled_amount_cents'], 20000);
      expect((stored['settlements'] as List), hasLength(1));
      expect((stored['settlements'] as List).first['txn_id'], 'inc1');

      // —— 第二次记到账：默认剩余 300.00；不选交易、用默认日期，直接全额结清 ——
      await _tap(tester, 'reimb_settle');
      expect(_text(tester, 'reimb_settle_hint'), '差旅垫付 · 剩余应收 ¥300.00');
      expect(_field(tester, 'reimb_settle_amount'), '300.00', reason: '第二次默认取新的剩余金额');
      final today = _ymd(DateTime.now());
      expect(_field(tester, 'reimb_settle_date'), today);
      await _tap(tester, 'reimb_settle_submit');

      expect(backend.settlePosts, hasLength(2));
      final body2 = backend.settlePosts[1].json;
      expect(body2['amount_cents'], 30000);
      expect(body2.containsKey('txn_id'), isFalse, reason: '未选择到账交易时不传 txn_id');
      final settledAt2 = DateTime.parse(body2['settled_at'] as String).toLocal();
      expect(_ymd(settledAt2), today);

      // —— 已结清后的详情：不再可操作，显示两笔到账记录 ——
      expect(find.descendant(of: find.byKey(const Key('reimb_detail_badge')), matching: find.text('已结清')), findsOneWidget);
      expect(_text(tester, 'reimb_detail_remaining'), '¥0.00');
      expect(_text(tester, 'reimb_detail_settled'), '¥500.00');
      expect(_text(tester, 'reimb_settlement_count'), '2 笔');
      final row2 = find.byKey(const ValueKey('reimb_settlement_settle-2'));
      expect(row2, findsOneWidget);
      expect(find.descendant(of: row2, matching: find.text('+¥300.00')), findsOneWidget);
      expect(find.descendant(of: row2, matching: find.text('未关联到账交易')), findsOneWidget);
      expect(find.text('已记录到账 ¥300.00'), findsOneWidget);

      expect(tester.widget<FilledButton>(find.byKey(const Key('reimb_settle'))).onPressed, isNull, reason: '已结清后「记到账」禁用');
      expect(tester.widget<OutlinedButton>(find.byKey(const Key('reimb_writeoff'))).onPressed, isNull, reason: '已结清后「核销剩余」禁用');
      expect(tester.widget<OutlinedButton>(find.byKey(const Key('reimb_edit'))).onPressed, isNotNull, reason: '已结清后仍可编辑标题/备注');
      expect(tester.widget<TextButton>(find.byKey(const Key('reimb_delete'))).onPressed, isNotNull, reason: '已结清后仍可删除？见下：有到账会被服务端 409 拦截');
      expect(backend.items['r1']!['status'], 'settled');
    });

    testWidgets('记到账：金额/日期非法时内联提示且不发请求；超剩余 400 展示服务端原文、表单不关闭、数据不变；修正为部分到账成功', (tester) async {
      final backend = _Backend(seed: [
        _view(id: 'r1', title: '差旅垫付', expectedCents: 10000),
      ]);
      await _pumpList(tester, _TestState(), backend);
      await _openDetail(tester, 'r1');
      await _tap(tester, 'reimb_settle');
      expect(_field(tester, 'reimb_settle_amount'), '100.00');

      // 本地金额非法
      await _enter(tester, 'reimb_settle_amount', 'abc');
      await _tap(tester, 'reimb_settle_submit');
      expect(find.byKey(const Key('reimb_settle_amount_error')), findsOneWidget);
      expect(_text(tester, 'reimb_settle_amount_error'), '金额格式不正确，请输入数字（如 12.50）');
      expect(backend.settlePosts, isEmpty, reason: '本地校验失败不得发请求');

      await _enter(tester, 'reimb_settle_amount', '12.345');
      await _tap(tester, 'reimb_settle_submit');
      expect(_text(tester, 'reimb_settle_amount_error'), '金额最多保留两位小数');
      expect(backend.settlePosts, isEmpty);

      await _enter(tester, 'reimb_settle_amount', '0');
      await _tap(tester, 'reimb_settle_submit');
      expect(_text(tester, 'reimb_settle_amount_error'), '金额必须大于 0');
      expect(backend.settlePosts, isEmpty);

      // 本地日期非法
      await _enter(tester, 'reimb_settle_amount', '50');
      await _enter(tester, 'reimb_settle_date', '2026-02-30');
      await _tap(tester, 'reimb_settle_submit');
      expect(find.byKey(const Key('reimb_settle_date_error')), findsOneWidget);
      expect(_text(tester, 'reimb_settle_date_error'), '日期格式应为 YYYY-MM-DD（如 2026-11-20）');
      expect(backend.settlePosts, isEmpty, reason: '日期非法不得发请求');

      // —— 超剩余 400：服务端返回 amount_exceeds_remaining，原文展示 ——
      await _enter(tester, 'reimb_settle_amount', '120.00');
      await _enter(tester, 'reimb_settle_date', '2026-12-20');
      await _tap(tester, 'reimb_settle_submit');
      expect(backend.settlePosts, hasLength(1));
      expect(backend.settlePosts.single.json['amount_cents'], 12000);
      const serverMsg = '结算金额超过剩余应收：剩余 100.00 元（10000 分），本次 120.00 元';
      expect(find.byKey(const Key('reimb_settle_sheet')), findsOneWidget, reason: '失败后底部表单保持打开');
      expect(find.byKey(const Key('reimb_settle_error')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('reimb_settle_error')), matching: find.text(serverMsg)), findsOneWidget);
      expect(find.byKey(const Key('reimb_settle_amount_error')), findsNothing, reason: '400 走提交错误，不是本地金额校验');
      // 数据未被改动：后端仍 0 到账；底层详情页仍是待报销、剩余 100.00
      expect(backend.items['r1']!['settled_amount_cents'], 0);
      expect(backend.items['r1']!['status'], 'open');
      expect((backend.items['r1']!['settlements'] as List), isEmpty);
      expect(_text(tester, 'reimb_detail_remaining'), '¥100.00');

      // 提交按钮恢复可用，表单仍可编辑
      expect(tester.widget<FilledButton>(find.byKey(const Key('reimb_settle_submit'))).onPressed, isNotNull);
      expect(_field(tester, 'reimb_settle_amount'), '120.00');

      // 修正为部分到账 50.00 后成功
      await _enter(tester, 'reimb_settle_amount', '50');
      await _tap(tester, 'reimb_settle_submit');
      expect(backend.settlePosts, hasLength(2));
      expect(backend.settlePosts[1].json['amount_cents'], 5000);
      expect(find.byKey(const Key('reimb_settle_sheet')), findsNothing);
      expect(find.descendant(of: find.byKey(const Key('reimb_detail_badge')), matching: find.text('部分到账')), findsOneWidget);
      expect(_text(tester, 'reimb_detail_remaining'), '¥50.00');
      expect(_text(tester, 'reimb_detail_settled'), '¥50.00');
      expect(_text(tester, 'reimb_settlement_count'), '1 笔');
      expect(backend.items['r1']!['status'], 'partial');
      expect(backend.items['r1']!['remaining_cents'], 5000);
      expect(find.text('已记录到账 ¥50.00'), findsOneWidget);
    });

    testWidgets('记到账 409 状态错误：展示服务端 message、不崩溃；重试成功后变为已结清', (tester) async {
      final backend = _Backend(seed: [
        _view(id: 'r1', title: '差旅垫付', expectedCents: 10000),
      ]);
      await _pumpList(tester, _TestState(), backend);
      await _openDetail(tester, 'r1');
      await _tap(tester, 'reimb_settle');

      var conflict = true;
      backend.intercept = (req) async {
        if (req.method == 'POST' && req.path.endsWith('/settle') && conflict) {
          conflict = false;
          return _err(409, 'reimbursement_state_changed', '报销单状态已变化，请刷新后重试');
        }
        return null;
      };
      await _tap(tester, 'reimb_settle_submit');
      expect(find.byKey(const Key('reimb_settle_error')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('reimb_settle_error')), matching: find.text('报销单状态已变化，请刷新后重试')), findsOneWidget);
      expect(find.byKey(const Key('reimb_settle_sheet')), findsOneWidget, reason: '409 后不关闭表单、不崩溃');
      expect(backend.items['r1']!['status'], 'open');
      expect(backend.items['r1']!['settled_amount_cents'], 0);
      expect(tester.widget<FilledButton>(find.byKey(const Key('reimb_settle_submit'))).onPressed, isNotNull);

      // 再次提交（intercept 已放行）成功：默认剩余全额 → 已结清
      await _tap(tester, 'reimb_settle_submit');
      expect(backend.settlePosts, hasLength(2));
      expect(backend.settlePosts.last.json['amount_cents'], 10000);
      expect(find.byKey(const Key('reimb_settle_sheet')), findsNothing);
      expect(find.descendant(of: find.byKey(const Key('reimb_detail_badge')), matching: find.text('已结清')), findsOneWidget);
      expect(_text(tester, 'reimb_detail_remaining'), '¥0.00');
      expect(find.byKey(const Key('reimb_settle_error')), findsNothing);
    });

    testWidgets('记到账：可用日期选择器改到账日期；关联已不存在的收入交易 404 展示服务端 message', (tester) async {
      final txns = <Map<String, dynamic>>[
        _tx(id: 'inc1', type: 'income', amount: 100.0, category: '报销', owner: 'me'),
      ];
      final backend = _Backend(
        txns: txns,
        seed: [_view(id: 'r1', title: '差旅垫付', expectedCents: 10000)],
      );
      backend.intercept = (req) async {
        if (req.method == 'POST' && req.path.endsWith('/settle')) {
          return _err(404, 'txn_not_found', '暂未找到 id 为 inc-ghost 的交易');
        }
        return null;
      };
      await _pumpList(tester, _TestState(txns: txns), backend);
      await _openDetail(tester, 'r1');
      await _tap(tester, 'reimb_settle');

      // 日期选择器
      await _tap(tester, 'reimb_settle_date_pick');
      expect(find.byType(DatePickerDialog), findsOneWidget);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(find.byType(DatePickerDialog), findsNothing);
      expect(_field(tester, 'reimb_settle_date'), _ymd(DateTime.now()));

      await _tap(tester, 'reimb_settle_submit');
      expect(backend.settlePosts, hasLength(1));
      expect(backend.settlePosts.single.json['amount_cents'], 10000);
      expect(find.descendant(of: find.byKey(const Key('reimb_settle_error')), matching: find.text('暂未找到 id 为 inc-ghost 的交易')), findsOneWidget);
      expect(find.byKey(const Key('reimb_settle_sheet')), findsOneWidget);
    });
  });

  /* ------------------------------------------------------------------------ */
  /* 6) 核销剩余                                                              */
  /* ------------------------------------------------------------------------ */
  group('核销剩余', () {
    testWidgets('二次确认说明剩余将转个人承担；取消不发请求；确认后 POST write-off 并更新为已核销、剩余清零、按钮禁用', (tester) async {
      final backend = _Backend(seed: [
        _view(
          id: 'r1',
          title: '团建餐费',
          status: 'partial',
          expectedCents: 10000,
          settledCents: 4000,
          settlements: [_settlement('s1', 4000, reimbursementId: 'r1')],
        ),
      ]);
      await _pumpList(tester, _TestState(), backend);
      await _openDetail(tester, 'r1');
      expect(find.descendant(of: find.byKey(const Key('reimb_detail_badge')), matching: find.text('部分到账')), findsOneWidget);
      expect(_text(tester, 'reimb_detail_remaining'), '¥60.00');
      expect(_text(tester, 'reimb_detail_written_off'), '¥0.00');

      // —— 打开确认框，取消 ——
      await _tap(tester, 'reimb_writeoff');
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('核销剩余'), findsWidgets);
      expect(find.byKey(const Key('reimb_writeoff_message')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('reimb_writeoff_message')), matching: find.textContaining('¥60.00')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('reimb_writeoff_message')), matching: find.textContaining('将转为你个人承担')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('reimb_writeoff_message')), matching: find.textContaining('不可撤销')), findsOneWidget);
      expect(backend.writeOffPosts, isEmpty);

      await _tap(tester, 'reimb_writeoff_cancel');
      expect(find.byType(AlertDialog), findsNothing);
      expect(backend.writeOffPosts, isEmpty, reason: '取消不得发送 write-off 请求');
      expect(backend.items['r1']!['status'], 'partial');
      expect(_text(tester, 'reimb_detail_remaining'), '¥60.00');

      // —— 再次打开并确认 ——
      await _tap(tester, 'reimb_writeoff');
      await _tap(tester, 'reimb_writeoff_confirm');
      expect(backend.writeOffPosts, hasLength(1));
      final req = backend.writeOffPosts.single;
      expect(req.path, '/api/reimbursements/r1/write-off');
      // 界面不传 amount_cents：服务端按当前剩余全额核销。
      expect(req.json.containsKey('amount_cents'), isFalse);
      expect(req.json.containsKey('amount'), isFalse);

      expect(find.byType(AlertDialog), findsNothing);
      expect(find.descendant(of: find.byKey(const Key('reimb_detail_badge')), matching: find.text('已核销')), findsOneWidget);
      expect(_text(tester, 'reimb_detail_remaining'), '¥0.00');
      expect(_text(tester, 'reimb_detail_written_off'), '¥60.00');
      expect(_text(tester, 'reimb_detail_expected'), '¥100.00');
      expect(_text(tester, 'reimb_detail_settled'), '¥40.00');
      expect(_sel(tester, 'reimb_detail_status'), '已核销');
      expect(find.text('已核销剩余 ¥60.00，转为个人承担'), findsOneWidget);
      // 到账记录仍在
      expect(_text(tester, 'reimb_settlement_count'), '1 笔');
      expect(find.byKey(const ValueKey('reimb_settlement_s1')), findsOneWidget);

      // 已核销后记到账 / 核销剩余禁用
      expect(tester.widget<FilledButton>(find.byKey(const Key('reimb_settle'))).onPressed, isNull);
      expect(tester.widget<OutlinedButton>(find.byKey(const Key('reimb_writeoff'))).onPressed, isNull);

      // 后端状态
      final stored = backend.items['r1']!;
      expect(stored['status'], 'written_off');
      expect(stored['written_off_cents'], 6000);
      expect(stored['settled_amount_cents'], 4000);
      expect(stored['remaining_cents'], 0);
      expect((stored['settlements'] as List), hasLength(1), reason: '核销不清空已有到账记录');
    });

    testWidgets('核销 409 状态错误：展示服务端 message、不崩溃、保持原状态；刷新详情后恢复真实状态', (tester) async {
      final backend = _Backend(seed: [
        _view(id: 'r2', title: '差旅垫付', expectedCents: 5000, dueDate: '2026-12-01'),
      ]);
      await _pumpList(tester, _TestState(), backend);
      await _openDetail(tester, 'r2');
      expect(find.descendant(of: find.byKey(const Key('reimb_detail_badge')), matching: find.text('待报销')), findsOneWidget);

      var conflict = true;
      backend.intercept = (req) async {
        if (req.method == 'POST' && req.path.endsWith('/write-off') && conflict) {
          conflict = false;
          // 模拟并发：另一台设备已把该单结清
          backend.items['r2']!['settled_amount_cents'] = 5000;
          backend.items['r2']!['remaining_cents'] = 0;
          backend.items['r2']!['settled_amount'] = 50.0;
          backend.items['r2']!['remaining_amount'] = 0.0;
          backend.items['r2']!['status'] = 'settled';
          return _err(409, 'reimbursement_state_changed', '报销单状态已变化，请刷新后重试');
        }
        return null;
      };

      await _tap(tester, 'reimb_writeoff');
      expect(find.byKey(const Key('reimb_writeoff_message')), findsOneWidget);
      await _tap(tester, 'reimb_writeoff_confirm');
      expect(backend.writeOffPosts, hasLength(1));
      expect(find.byType(AlertDialog), findsNothing);

      // 详情页不崩溃：仍停留在详情、展示 409 服务端 message（横幅 + SnackBar），本地视图保持旧数据直至刷新
      expect(find.byKey(const Key('reimb_detail_title')), findsOneWidget);
      expect(find.text('报销详情'), findsOneWidget);
      expect(find.byKey(const Key('reimb_detail_error_banner')), findsOneWidget);
      expect(_text(tester, 'reimb_detail_error'), '报销单状态已变化，请刷新后重试');
      expect(find.text('报销单状态已变化，请刷新后重试'), findsWidgets);
      expect(find.descendant(of: find.byKey(const Key('reimb_detail_badge')), matching: find.text('待报销')), findsOneWidget);
      expect(_text(tester, 'reimb_detail_remaining'), '¥50.00');
      // 操作按钮恢复可用（busy 复位）
      expect(tester.widget<FilledButton>(find.byKey(const Key('reimb_settle'))).onPressed, isNotNull);
      expect(tester.widget<OutlinedButton>(find.byKey(const Key('reimb_writeoff'))).onPressed, isNotNull);

      // 点 AppBar 刷新：拉到服务端真实状态「已结清」，错误横幅清除，按钮禁用
      backend.intercept = null;
      bool isDetailGet(_Req r) => r.method == 'GET' && r.path == '/api/reimbursements/r2';
      final getCountBefore = backend.requests.where(isDetailGet).length;
      await _tap(tester, 'reimb_detail_refresh');
      // 刷新详情只发一次详情 GET；成功后 onChanged 会额外通知列表重新加载（列表 GET）。
      expect(backend.requests.where(isDetailGet).length, getCountBefore + 1);
      expect(backend.requests.last.path, '/api/reimbursements');
      expect(find.byKey(const Key('reimb_detail_error_banner')), findsNothing);
      expect(find.descendant(of: find.byKey(const Key('reimb_detail_badge')), matching: find.text('已结清')), findsOneWidget);
      expect(_text(tester, 'reimb_detail_remaining'), '¥0.00');
      expect(tester.widget<FilledButton>(find.byKey(const Key('reimb_settle'))).onPressed, isNull);
      expect(tester.widget<OutlinedButton>(find.byKey(const Key('reimb_writeoff'))).onPressed, isNull);
    });
  });

  /* ------------------------------------------------------------------------ */
  /* 7) 删除                                                                  */
  /* ------------------------------------------------------------------------ */
  group('删除报销单', () {
    testWidgets('删除需二次确认：取消不发请求；确认后 DELETE 并返回列表、刷新数据、显示 SnackBar', (tester) async {
      final backend = _Backend(seed: [
        _view(id: 'r1', title: '差旅垫付', expectedCents: 12345),
        _view(id: 'r2', title: '团建餐费', expectedCents: 5000),
      ]);
      await _pumpList(tester, _TestState(), backend);
      await _openDetail(tester, 'r1');
      expect(find.text('报销详情'), findsOneWidget);

      // 打开确认框后取消
      await _tap(tester, 'reimb_delete');
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text('删除报销单'), findsOneWidget);
      expect(find.byKey(const Key('reimb_delete_message')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('reimb_delete_message')), matching: find.textContaining('不可恢复')), findsOneWidget);
      expect(backend.deleteRequests, isEmpty);
      await _tap(tester, 'reimb_confirm_cancel');
      expect(find.byType(AlertDialog), findsNothing);
      expect(backend.deleteRequests, isEmpty, reason: '取消不得发送 DELETE');
      expect(find.text('报销详情'), findsOneWidget, reason: '取消后仍在详情页');
      expect(backend.items.containsKey('r1'), isTrue);

      // 再次删除并确认
      await _tap(tester, 'reimb_delete');
      await _tap(tester, 'reimb_confirm_ok');
      expect(backend.deleteRequests, hasLength(1));
      final del = backend.deleteRequests.single;
      expect(del.method, 'DELETE');
      expect(del.path, '/api/reimbursements/r1');
      expect(backend.items.containsKey('r1'), isFalse);

      // 回到列表：刷新（GET）并只剩 r2；SnackBar 提示
      expect(find.text('报销详情'), findsNothing);
      expect(find.text('报销 / 垫付'), findsOneWidget);
      expect(find.byKey(const ValueKey('reimb_item_r1')), findsNothing);
      expect(find.byKey(const ValueKey('reimb_item_r2')), findsOneWidget);
      expect(_text(tester, 'reimb_count_all'), '1');
      expect(_text(tester, 'reimb_receivable_total'), '¥50.00');
      expect(find.text('已删除报销单'), findsOneWidget);
      expect(backend.requests.last.method, 'GET');
      expect(backend.requests.where((r) => r.method == 'DELETE'), hasLength(1));

      // 删掉最后一张后列表进入空态
      await _openDetail(tester, 'r2');
      await _tap(tester, 'reimb_delete');
      await _tap(tester, 'reimb_confirm_ok');
      expect(backend.items, isEmpty);
      expect(find.text('还没有报销单'), findsOneWidget);
      expect(find.byKey(const Key('reimb_empty')), findsOneWidget);
    });

    testWidgets('删除 409：已有到账记录时展示友好文案「已有到账记录，请改为核销剩余」（覆盖服务端长文案），停留在详情不崩溃，可继续核销', (tester) async {
      final backend = _Backend(seed: [
        _view(
          id: 'r2',
          title: '团建餐费',
          status: 'partial',
          expectedCents: 10000,
          settledCents: 4000,
          dueDate: '2099-01-01',
          settlements: [_settlement('s1', 4000, reimbursementId: 'r2')],
        ),
      ]);
      await _pumpList(tester, _TestState(), backend);
      await _openDetail(tester, 'r2');
      expect(find.descendant(of: find.byKey(const Key('reimb_detail_badge')), matching: find.text('部分到账')), findsOneWidget);

      await _tap(tester, 'reimb_delete');
      await _tap(tester, 'reimb_confirm_ok');

      // 发出 DELETE，服务端 409 reimbursement_has_settlements（原文很长）→ UI 按 code 映射为产品指定文案
      expect(backend.deleteRequests, hasLength(1));
      expect(backend.deleteRequests.single.path, '/api/reimbursements/r2');
      expect(backend.items.containsKey('r2'), isTrue, reason: '删除失败，后端数据仍在');
      const friendly = '已有到账记录，请改为核销剩余';
      expect(find.text('报销详情'), findsOneWidget, reason: '409 后停留在详情页，不崩溃');
      expect(find.byKey(const Key('reimb_detail_error_banner')), findsOneWidget);
      expect(_text(tester, 'reimb_detail_error'), friendly);
      expect(find.text(friendly), findsWidgets, reason: '横幅 + SnackBar 都展示友好文案');
      expect(find.textContaining('如仅需放弃剩余应收请使用核销'), findsNothing, reason: '不直接暴露服务端长原文');
      // 数据未被本地误删，状态保持
      expect(find.descendant(of: find.byKey(const Key('reimb_detail_badge')), matching: find.text('部分到账')), findsOneWidget);
      expect(_text(tester, 'reimb_detail_remaining'), '¥60.00');
      expect(_text(tester, 'reimb_settlement_count'), '1 笔');
      // 按钮可用，按提示改为核销剩余
      expect(tester.widget<OutlinedButton>(find.byKey(const Key('reimb_writeoff'))).onPressed, isNotNull);
      await _tap(tester, 'reimb_writeoff');
      expect(find.byKey(const Key('reimb_writeoff_message')), findsOneWidget);
      await _tap(tester, 'reimb_writeoff_confirm');
      expect(backend.writeOffPosts, hasLength(1));
      expect(find.byKey(const Key('reimb_detail_error_banner')), findsNothing, reason: '后续操作成功清除旧错误');
      expect(find.descendant(of: find.byKey(const Key('reimb_detail_badge')), matching: find.text('已核销')), findsOneWidget);
      expect(_text(tester, 'reimb_detail_remaining'), '¥0.00');
      expect(backend.items['r2']!['status'], 'written_off');
    });
  });

  /* ------------------------------------------------------------------------ */
  /* 8) 编辑                                                                  */
  /* ------------------------------------------------------------------------ */
  group('编辑报销单', () {
    testWidgets('无结算的 open 单据可改标题/金额/对方/到期日/备注，PATCH 带 expected_amount_cents，保存后详情与列表同步', (tester) async {
      final backend = _Backend(seed: [
        _view(
          id: 'r1',
          title: '差旅垫付',
          expectedCents: 10000,
          counterparty: '公司财务部',
          note: '旧备注',
          sourceTxnId: 'tx-old',
        ),
      ]);
      await _pumpList(tester, _TestState(), backend);
      await _openDetail(tester, 'r1');
      await _tap(tester, 'reimb_edit');

      expect(find.text('编辑报销'), findsOneWidget);
      expect(find.byKey(const Key('reimb_form_amount_locked_hint')), findsNothing, reason: '未发生到账/核销，金额可改');
      expect(find.byKey(const Key('reimb_form_error')), findsNothing);
      expect(_field(tester, 'reimb_form_title'), '差旅垫付');
      expect(_field(tester, 'reimb_form_amount'), '100.00');
      expect(_field(tester, 'reimb_form_counterparty'), '公司财务部');
      expect(_field(tester, 'reimb_form_note'), '旧备注');
      // 编辑态不出现来源交易下拉；有来源时只读展示 id
      expect(find.byKey(const Key('reimb_form_source_txn')), findsNothing);
      expect(find.byKey(const Key('reimb_form_source_readonly')), findsOneWidget);
      expect(find.text('tx-old'), findsOneWidget);
      // 到期日未设置时的占位
      expect(find.descendant(of: find.byKey(const Key('reimb_form_due_date')), matching: find.text('选择到期日')), findsOneWidget);
      // 按钮文案为「保存修改」
      expect(find.descendant(of: find.byKey(const Key('reimb_form_submit')), matching: find.text('保存修改')), findsOneWidget);

      // 非法金额同样内联拦截
      await _enter(tester, 'reimb_form_amount', '150.555');
      await _tap(tester, 'reimb_form_submit');
      expect(_text(tester, 'reimb_form_amount_error'), '金额最多保留两位小数');
      expect(backend.patchRequests, isEmpty);

      await _enter(tester, 'reimb_form_title', '差旅垫付（改）');
      await _enter(tester, 'reimb_form_amount', '150.50');
      await _enter(tester, 'reimb_form_note', '补开发票');
      await _tap(tester, 'reimb_form_due_date');
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      final today = _ymd(DateTime.now());
      await _tap(tester, 'reimb_form_submit');

      expect(backend.patchRequests, hasLength(1));
      final req = backend.patchRequests.single;
      expect(req.method, 'PATCH');
      expect(req.path, '/api/reimbursements/r1');
      final body = req.json;
      expect(body['title'], '差旅垫付（改）');
      expect(body['expected_amount_cents'], 15050);
      expect(body['expected_amount_cents'], isA<int>());
      expect(body['counterparty'], '公司财务部');
      expect(body['due_date'], today);
      expect(body['note'], '补开发票');
      expect(body.containsKey('source_txn_id'), isFalse, reason: '来源交易不可编辑，不随 PATCH 提交');

      // 回到详情：新值生效，错误清除，SnackBar
      expect(find.text('编辑报销'), findsNothing);
      expect(find.text('报销详情'), findsOneWidget);
      expect(_text(tester, 'reimb_detail_title'), '差旅垫付（改）');
      expect(_text(tester, 'reimb_detail_remaining'), '¥150.50');
      expect(_text(tester, 'reimb_detail_expected'), '¥150.50');
      expect(_sel(tester, 'reimb_detail_due'), today);
      expect(_sel(tester, 'reimb_detail_note'), '补开发票');
      expect(find.text('已保存修改'), findsOneWidget);
      expect(backend.items['r1']!['expected_amount_cents'], 15050);
      expect(backend.items['r1']!['remaining_cents'], 15050);
      expect(backend.items['r1']!['status'], 'open');
    });

    testWidgets('已有到账时金额只读并提示（不提交 expected_amount_cents），仍可改标题与备注；PATCH 409 reimbursement_locked 展示后重试成功', (tester) async {
      final backend = _Backend(seed: [
        _view(
          id: 'r2',
          title: '团建餐费',
          status: 'partial',
          expectedCents: 10000,
          settledCents: 4000,
          counterparty: '行政部',
          dueDate: '2099-01-01',
          note: '旧备注',
          settlements: [_settlement('s1', 4000, reimbursementId: 'r2')],
        ),
      ]);
      await _pumpList(tester, _TestState(), backend);
      await _openDetail(tester, 'r2');
      await _tap(tester, 'reimb_edit');
      expect(find.text('编辑报销'), findsOneWidget);

      // 只读提示 + 金额字段 readOnly + 按钮仍为「保存修改」
      expect(find.byKey(const Key('reimb_form_amount_locked_hint')), findsOneWidget);
      expect(find.byKey(const Key('reimb_edit_locked_hint')), findsOneWidget);
      expect(find.textContaining('已发生到账或核销：预计金额不可修改'), findsOneWidget);
      expect(tester.widget<TextField>(find.byKey(const Key('reimb_form_amount'))).readOnly, isTrue);
      expect(_field(tester, 'reimb_form_amount'), '100.00');
      expect(_field(tester, 'reimb_form_title'), '团建餐费');
      expect(_field(tester, 'reimb_form_note'), '旧备注');
      expect(find.descendant(of: find.byKey(const Key('reimb_form_submit')), matching: find.text('保存修改')), findsOneWidget);

      // 模拟服务端此刻已锁定（并发 / 过期本地状态）→ 首次 PATCH 返回 409 reimbursement_locked
      var lockedOnce = true;
      backend.intercept = (req) async {
        if (req.method == 'PATCH' && lockedOnce) {
          lockedOnce = false;
          return _err(409, 'reimbursement_locked', '已发生结算或核销的报销单不可修改预计金额');
        }
        return null;
      };
      await _enter(tester, 'reimb_form_title', '团建餐费（已到账部分）');
      await _enter(tester, 'reimb_form_note', '补充备注');
      await _tap(tester, 'reimb_form_submit');

      expect(backend.patchRequests, hasLength(1));
      final firstBody = backend.patchRequests.single.json;
      expect(firstBody.containsKey('expected_amount_cents'), isFalse, reason: '金额只读时不提交 expected_amount_cents');
      expect(firstBody['title'], '团建餐费（已到账部分）');
      expect(firstBody['note'], '补充备注');
      // 409：停留在表单并展示服务端 message，不崩溃；后端数据未变
      expect(find.text('编辑报销'), findsOneWidget);
      expect(find.byKey(const Key('reimb_form_error')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('reimb_form_error')), matching: find.text('已发生结算或核销的报销单不可修改预计金额')), findsOneWidget);
      expect(backend.items['r2']!['title'], '团建餐费');
      expect(tester.widget<FilledButton>(find.byKey(const Key('reimb_form_submit'))).onPressed, isNotNull);

      // 再次提交：仅改标题/备注成功
      await _tap(tester, 'reimb_form_submit');
      expect(backend.patchRequests, hasLength(2));
      final secondBody = backend.patchRequests[1].json;
      expect(secondBody.containsKey('expected_amount_cents'), isFalse);
      expect(secondBody['title'], '团建餐费（已到账部分）');
      expect(secondBody['note'], '补充备注');
      expect(secondBody['due_date'], '2099-01-01', reason: '未改动的到期日原样回传');

      expect(find.text('编辑报销'), findsNothing);
      expect(find.text('报销详情'), findsOneWidget);
      expect(_text(tester, 'reimb_detail_title'), '团建餐费（已到账部分）');
      expect(_sel(tester, 'reimb_detail_note'), '补充备注');
      expect(_text(tester, 'reimb_detail_remaining'), '¥60.00', reason: '金额未被改动');
      expect(_text(tester, 'reimb_detail_expected'), '¥100.00');
      expect(find.descendant(of: find.byKey(const Key('reimb_detail_badge')), matching: find.text('部分到账')), findsOneWidget);
      expect(find.text('已保存修改'), findsOneWidget);

      final stored = backend.items['r2']!;
      expect(stored['title'], '团建餐费（已到账部分）');
      expect(stored['note'], '补充备注');
      expect(stored['expected_amount_cents'], 10000);
      expect(stored['status'], 'partial');
    });

    testWidgets('已核销单据金额只读，仍可改备注；编辑页保存失败 400 内联展示服务端 message', (tester) async {
      final backend = _Backend(seed: [
        _view(id: 'r3', title: '团建超支', status: 'written_off', expectedCents: 3000, writtenOffCents: 3000, note: '旧备注'),
      ]);
      backend.intercept = (req) async {
        if (req.method == 'PATCH') return _err(400, 'invalid_body', 'title 不能为空');
        return null;
      };
      await _pumpList(tester, _TestState(), backend);
      await _openDetail(tester, 'r3');
      expect(tester.widget<FilledButton>(find.byKey(const Key('reimb_settle'))).onPressed, isNull);
      expect(tester.widget<OutlinedButton>(find.byKey(const Key('reimb_writeoff'))).onPressed, isNull);
      await _tap(tester, 'reimb_edit');
      expect(find.byKey(const Key('reimb_form_amount_locked_hint')), findsOneWidget);
      expect(tester.widget<TextField>(find.byKey(const Key('reimb_form_amount'))).readOnly, isTrue);
      await _enter(tester, 'reimb_form_title', '团建超支（已核销）');
      await _enter(tester, 'reimb_form_note', '新备注');
      await _tap(tester, 'reimb_form_submit');
      expect(backend.patchRequests, hasLength(1));
      expect(backend.patchRequests.single.json.containsKey('expected_amount_cents'), isFalse);
      expect(find.text('编辑报销'), findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('reimb_form_error')), matching: find.text('title 不能为空')), findsOneWidget);
      expect(backend.items['r3']!['title'], '团建超支');

      // 放行后重试成功
      backend.intercept = null;
      await _tap(tester, 'reimb_form_submit');
      expect(backend.patchRequests, hasLength(2));
      expect(find.text('报销详情'), findsOneWidget);
      expect(_text(tester, 'reimb_detail_title'), '团建超支（已核销）');
      expect(_sel(tester, 'reimb_detail_note'), '新备注');
      expect(_text(tester, 'reimb_detail_written_off'), '¥30.00');
      expect(find.descendant(of: find.byKey(const Key('reimb_detail_badge')), matching: find.text('已核销')), findsOneWidget);
    });
  });

  /* ------------------------------------------------------------------------ */
  /* 9) 详情边缘：来源交易缺失 / 到期日空 / 404 刷新                              */
  /* ------------------------------------------------------------------------ */
  group('详情边缘与容错', () {
    testWidgets('无来源交易显示「未关联垫付交易」；无备注/到期日显示占位；账本中找不到收入交易时回退显示 txnId', (tester) async {
      final backend = _Backend(seed: [
        _view(
          id: 'r1',
          title: '零星垫付',
          expectedCents: 8000,
          settledCents: 3000,
          status: 'partial',
          counterparty: null,
          note: null,
          dueDate: null,
          settlements: [_settlement('s1', 3000, txnId: 'inc-ghost', reimbursementId: 'r1')],
        ),
      ]);
      await _pumpList(tester, _TestState(), backend);
      await _openDetail(tester, 'r1');

      expect(_sel(tester, 'reimb_detail_counterparty'), '未填写');
      expect(_sel(tester, 'reimb_detail_note'), '无');
      expect(_sel(tester, 'reimb_detail_due'), '未设置');
      expect(find.byKey(const Key('reimb_detail_source_none')), findsOneWidget);
      expect(find.text('未关联垫付交易'), findsOneWidget);
      final row = find.byKey(const ValueKey('reimb_settlement_s1'));
      expect(find.descendant(of: row, matching: find.text('关联到账交易：inc-ghost')), findsOneWidget);
      expect(find.descendant(of: row, matching: find.text('+¥30.00')), findsOneWidget);
    });

    testWidgets('详情刷新遇到 404：保留旧数据并内联展示服务端 message，不崩溃', (tester) async {
      final backend = _Backend(seed: [
        _view(id: 'r1', title: '差旅垫付', expectedCents: 12345),
      ]);
      await _pumpList(tester, _TestState(), backend);
      await _openDetail(tester, 'r1');
      backend.intercept = (req) async => _err(404, 'reimbursement_not_found', '报销单不存在或已被删除');
      await _tap(tester, 'reimb_detail_refresh');

      expect(find.text('报销详情'), findsOneWidget);
      expect(find.byKey(const Key('reimb_detail_error_banner')), findsOneWidget);
      expect(_text(tester, 'reimb_detail_error'), '报销单不存在或已被删除');
      expect(_text(tester, 'reimb_detail_title'), '差旅垫付');
      expect(_text(tester, 'reimb_detail_remaining'), '¥123.45');

      // 恢复后再次刷新清除错误
      backend.intercept = null;
      backend.items['r1']!['settled_amount_cents'] = 12345;
      backend.items['r1']!['remaining_cents'] = 0;
      backend.items['r1']!['settled_amount'] = 123.45;
      backend.items['r1']!['remaining_amount'] = 0.0;
      backend.items['r1']!['status'] = 'settled';
      await _tap(tester, 'reimb_detail_refresh');
      expect(find.byKey(const Key('reimb_detail_error_banner')), findsNothing);
      expect(find.descendant(of: find.byKey(const Key('reimb_detail_badge')), matching: find.text('已结清')), findsOneWidget);
      expect(_text(tester, 'reimb_detail_remaining'), '¥0.00');
      expect(tester.widget<FilledButton>(find.byKey(const Key('reimb_settle'))).onPressed, isNull);
    });
  });
}
