// 购买流程测试用本地 HTTP 桩：在环回地址上按真实接口契约应答，
// 让 repository / 页面走真实的 ApiClient（不 mock 业务方法本身）。
//
// 与 server/src/lib/purchase-flow.ts 对齐的要点：
//  * 提交（commit）以 receipt_id + 规范化 payload 幂等；同一小票号不同内容 → 409 receipt_payload_conflict + differences。
//  * 部分完成的小票可以只重提失败步骤（steps 收窄），payload hash 不变。
//  * 购物计划 match 回执只有 run_id/status/version/items/summary（没有 title），页面需要补读 run。
//  * family 视图只暴露 title / qty / status。
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:lifeos_app/features/purchase_flow/purchase_flow_models.dart';

/// 一个被假服务端记录到的请求。[path] 已去掉 `/api/` 前缀。
class RecordedRequest {
  RecordedRequest({
    required this.method,
    required this.path,
    required this.body,
    required this.query,
  });

  final String method;
  final String path;
  final Map<String, dynamic> body;
  final Map<String, String> query;

  @override
  String toString() => '$method $path';
}

class FakeReply {
  const FakeReply(this.status, this.body);

  final int status;
  final Object? body;
}

/// 键排序后的稳定 JSON 字符串，用来模拟服务端的 payload hash。
String canonicalJson(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((k) => k.toString()).toList()..sort();
    return '{${keys.map((k) => '${jsonEncode(k)}:${canonicalJson(value[k])}').join(',')}}';
  }
  if (value is List) {
    return '[${value.map(canonicalJson).join(',')}]';
  }
  if (value is num) return value.toString();
  return jsonEncode(value);
}

List<Map<String, dynamic>> diffFields(
  Map<String, dynamic> stored,
  Map<String, dynamic> incoming,
) {
  final keys = <String>{...stored.keys, ...incoming.keys};
  final out = <Map<String, dynamic>>[];
  for (final k in keys) {
    if (canonicalJson(stored[k]) != canonicalJson(incoming[k])) {
      out.add(<String, dynamic>{
        'field': k,
        'stored': stored[k],
        'incoming': incoming[k],
      });
    }
  }
  return out;
}

/// 去掉控制字段后的“小票内容”（服务端 payload hash 的参与字段）。
Map<String, dynamic> receiptPayloadOf(Map<String, dynamic> body) {
  final out = Map<String, dynamic>.from(body);
  for (final k in const <String>[
    'receipt_id',
    'steps',
    'transaction_choice',
    'save_draft',
  ]) {
    out.remove(k);
  }
  return out;
}

String _nowIso() => DateTime.now().toUtc().toIso8601String();

String _fmtNum(num? n) {
  if (n == null) return '0';
  if (n == n.roundToDouble()) return n.round().toString();
  return n.toStringAsFixed(1);
}

num? _leadingNumber(String text) {
  final m = RegExp(r'^\s*(\d+(?:\.\d+)?)').firstMatch(text);
  if (m == null) return null;
  return num.tryParse(m.group(1)!);
}

class FakePurchaseFlowServer {
  FakePurchaseFlowServer._(this._server) {
    _server.listen(_handle);
  }

  static Future<FakePurchaseFlowServer> start() async {
    final s = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    return FakePurchaseFlowServer._(s);
  }

  final HttpServer _server;
  final List<RecordedRequest> requests = <RecordedRequest>[];

  /// 购物清单行（GET /api/shopping 的 items）。测试可整表替换。
  List<Map<String, dynamic>> shoppingItems = <Map<String, dynamic>>[
    <String, dynamic>{
      'id': 's1',
      'title': '牛奶',
      'qty': '2 盒',
      'unit': '盒',
      'owner_id': 'u1',
      'claimed_by': null,
      'is_done': false,
      'deleted_at': null,
    },
    <String, dynamic>{
      'id': 's2',
      'title': '鸡蛋',
      'qty': '10 个',
      'unit': '个',
      'owner_id': 'u1',
      'claimed_by': '小明',
      'is_done': false,
      'deleted_at': null,
    },
  ];

  final Map<String, Map<String, dynamic>> runs =
      <String, Map<String, dynamic>>{};
  final Map<String, Map<String, dynamic>> receipts =
      <String, Map<String, dynamic>>{};

  /// 共享授权：run_id → 授权列表（按 share_id 识别；撤销只改状态不删除）。
  final Map<String, List<Map<String, dynamic>>> runShares =
      <String, List<Map<String, dynamic>>>{};
  final Map<String, String> _receiptHashes = <String, String>{};
  final Map<String, Map<String, dynamic>> _storedPayloads =
      <String, Map<String, dynamic>>{};

  /// 新小票首次提交时这些步骤失败（每次提交消耗一个）；用于构造 partial 场景。
  final List<String> failOnceSteps = <String>[];

  int _seq = 0;

  FakeReply Function(RecordedRequest req, FakePurchaseFlowServer srv)?
  onPreview;
  FakeReply Function(RecordedRequest req, FakePurchaseFlowServer srv)? onCommit;
  FakeReply Function(RecordedRequest req, FakePurchaseFlowServer srv)?
  onListShopping;
  FakeReply Function(RecordedRequest req, FakePurchaseFlowServer srv)? onMatch;
  FakeReply Function(RecordedRequest req, FakePurchaseFlowServer srv)? onGetRun;
  FakeReply Function(RecordedRequest req, FakePurchaseFlowServer srv)?
  onGetReceipt;
  FakeReply Function(RecordedRequest req, FakePurchaseFlowServer srv)?
  onUndoReceipt;
  FakeReply Function(RecordedRequest req, FakePurchaseFlowServer srv)?
  onUndoRun;
  FakeReply Function(RecordedRequest req, FakePurchaseFlowServer srv)?
  onGetFamily;
  FakeReply Function(RecordedRequest req, FakePurchaseFlowServer srv)?
  onCreateRun;
  FakeReply Function(RecordedRequest req, FakePurchaseFlowServer srv)?
  onListShares;
  FakeReply Function(RecordedRequest req, FakePurchaseFlowServer srv)? onShare;
  FakeReply Function(RecordedRequest req, FakePurchaseFlowServer srv)?
  onRevokeShares;

  String get baseUrl => 'http://127.0.0.1:${_server.port}';

  Future<void> close() => _server.close(force: true);

  List<RecordedRequest> requestsTo(String method, String path) =>
      <RecordedRequest>[
        for (final r in requests)
          if (r.method == method && r.path == path) r,
      ];

  List<RecordedRequest> requestsWhere(bool Function(RecordedRequest r) test) =>
      <RecordedRequest>[
        for (final r in requests)
          if (test(r)) r,
      ];

  // ---------------------------------------------------------------------------
  // HTTP 管线
  // ---------------------------------------------------------------------------

  Future<void> _handle(HttpRequest req) async {
    try {
      final rawBody = await utf8.decoder.bind(req).join();
      dynamic decoded;
      if (rawBody.trim().isNotEmpty) decoded = jsonDecode(rawBody);
      final rawPath = req.uri.path;
      final record = RecordedRequest(
        method: req.method,
        path: rawPath.startsWith('/api/') ? rawPath.substring(5) : rawPath,
        body: decoded is Map
            ? Map<String, dynamic>.from(decoded)
            : <String, dynamic>{},
        query: req.uri.queryParameters,
      );
      requests.add(record);
      final FakeReply reply;
      try {
        reply = _dispatch(record);
      } catch (e, st) {
        req.response.statusCode = 500;
        req.response.headers.set(
          HttpHeaders.contentTypeHeader,
          'application/json; charset=utf-8',
        );
        req.response.write(
          jsonEncode(<String, dynamic>{
            'error': 'fake_server_error',
            'message': '$e',
            'stack': '$st',
          }),
        );
        await req.response.close();
        return;
      }
      req.response.statusCode = reply.status;
      req.response.headers.set(
        HttpHeaders.contentTypeHeader,
        'application/json; charset=utf-8',
      );
      if (reply.body != null) req.response.write(jsonEncode(reply.body));
      await req.response.close();
    } catch (_) {
      try {
        await req.response.close();
      } catch (_) {}
    }
  }

  FakeReply _dispatch(RecordedRequest req) {
    final m = req.method;
    final p = req.path;
    final seg = p.split('/');
    if (m == 'GET' && p == 'shopping') {
      return (onListShopping ?? defaultListShopping)(req, this);
    }
    if (m == 'POST' && p == 'purchase-flow/receipts/preview') {
      return (onPreview ?? defaultPreview)(req, this);
    }
    if (m == 'POST' && p == 'purchase-flow/receipts/commit') {
      return (onCommit ?? defaultCommit)(req, this);
    }
    if (seg.length == 3 && seg[0] == 'purchase-flow' && seg[1] == 'receipts') {
      if (m == 'GET') return (onGetReceipt ?? defaultGetReceipt)(req, this);
    }
    if (seg.length == 4 && seg[0] == 'purchase-flow' && seg[1] == 'receipts') {
      if (m == 'POST' && seg[3] == 'undo') {
        return (onUndoReceipt ?? defaultUndoReceipt)(req, this);
      }
    }
    if (m == 'POST' && p == 'purchase-flow/shopping-runs') {
      return (onCreateRun ?? defaultCreateRun)(req, this);
    }
    if (seg.length >= 3 &&
        seg[0] == 'purchase-flow' &&
        seg[1] == 'shopping-runs') {
      if (seg.length == 3 && m == 'GET') {
        return (onGetRun ?? defaultGetRun)(req, this);
      }
      if (seg.length == 4 && seg[3] == 'family' && m == 'GET') {
        return (onGetFamily ?? defaultGetFamily)(req, this);
      }
      if (seg.length == 4 && seg[3] == 'match' && m == 'POST') {
        return (onMatch ?? defaultMatch)(req, this);
      }
      if (seg.length == 4 && seg[3] == 'undo' && m == 'POST') {
        return (onUndoRun ?? defaultUndoRun)(req, this);
      }
      if (seg.length >= 4 && seg[3] == 'shares') {
        if (seg.length == 4 && m == 'GET') {
          return (onListShares ?? defaultListShares)(req, this);
        }
        if (seg.length == 4 && m == 'POST') {
          return (onShare ?? defaultShareRun)(req, this);
        }
        if (seg.length == 5 &&
            seg[4] == 'revoke' &&
            (m == 'POST' || m == 'DELETE')) {
          return (onRevokeShares ?? defaultRevokeRunShares)(req, this);
        }
        if (seg.length == 4 && m == 'DELETE') {
          return (onRevokeShares ?? defaultRevokeRunShares)(req, this);
        }
      }
    }
    return FakeReply(404, <String, dynamic>{
      'error': 'not_found',
      'message': 'fake server has no route for $m $p',
    });
  }

  static String _segment(RecordedRequest req, int index) =>
      Uri.decodeComponent(req.path.split('/')[index]);

  // ---------------------------------------------------------------------------
  // 默认实现：共享授权（仅 owner 语义由服务端负责；假服务只按 run 是否存在判断）
  // ---------------------------------------------------------------------------

  FakeReply defaultListShares(
    RecordedRequest req,
    FakePurchaseFlowServer srv,
  ) {
    final runId = _segment(req, 2);
    if (!runs.containsKey(runId)) {
      return FakeReply(404, <String, dynamic>{
        'error': 'run_not_found',
        'message': '购物计划不存在或无权访问',
      });
    }
    return FakeReply(200, <String, dynamic>{
      'run_id': runId,
      'shares': <Map<String, dynamic>>[
        for (final s in runShares[runId] ?? const <Map<String, dynamic>>[])
          Map<String, dynamic>.from(s),
      ],
    });
  }

  Map<String, dynamic> _newShare(
    String runId, {
    required String scope,
    String? viewerId,
    Object? expiresAt,
  }) {
    return <String, dynamic>{
      'share_id': 'share-${++_seq}',
      'run_id': runId,
      'scope': scope,
      'viewer_id': viewerId,
      'status': 'active',
      'active': true,
      'granted_by': 'u1',
      'granted_at': '2026-12-27T04:00:00.000Z',
      'expires_at': expiresAt is String && expiresAt.trim().isNotEmpty
          ? expiresAt
          : null,
      'revoked_at': null,
    };
  }

  FakeReply defaultShareRun(
    RecordedRequest req,
    FakePurchaseFlowServer srv,
  ) {
    final runId = _segment(req, 2);
    if (!runs.containsKey(runId)) {
      return FakeReply(404, <String, dynamic>{
        'error': 'run_not_found',
        'message': '购物计划不存在或无权访问',
      });
    }
    final body = req.body;
    final scope = (body['scope'] ?? 'family').toString();
    final list = runShares.putIfAbsent(runId, () => <Map<String, dynamic>>[]);
    if (scope == 'family') {
      if (body['viewer_id'] != null ||
          body['member_id'] != null ||
          body['member_ids'] != null) {
        return FakeReply(400, <String, dynamic>{
          'error': 'invalid_share_scope',
          'message': 'scope=family 时不能同时指定 viewer_id/member_id/member_ids',
        });
      }
      list.add(_newShare(runId, scope: 'family', expiresAt: body['expires_at']));
    } else if (scope == 'member') {
      final viewers = <String>[];
      void add(Object? v) {
        final s = (v ?? '').toString().trim();
        if (s.isNotEmpty && !viewers.contains(s)) viewers.add(s);
      }
      add(body['viewer_id']);
      add(body['member_id']);
      final many = body['member_ids'];
      if (many is List) {
        for (final v in many) {
          add(v);
        }
      }
      if (viewers.isEmpty) {
        return FakeReply(400, <String, dynamic>{
          'error': 'invalid_share_target',
          'message': '指定成员共享需要 viewer_id',
        });
      }
      for (final v in viewers) {
        if (v == 'u1') {
          return FakeReply(400, <String, dynamic>{
            'error': 'invalid_share_target',
            'message': '不能把购物计划共享给自己（owner 默认可见）',
          });
        }
        list.add(
          _newShare(
            runId,
            scope: 'member',
            viewerId: v,
            expiresAt: body['expires_at'],
          ),
        );
      }
    } else {
      return FakeReply(400, <String, dynamic>{
        'error': 'invalid_share_scope',
        'message': 'scope 只能是 family 或 member',
      });
    }
    return FakeReply(201, <String, dynamic>{
      'run_id': runId,
      'shares': <Map<String, dynamic>>[
        for (final s in list) Map<String, dynamic>.from(s),
      ],
    });
  }

  FakeReply defaultRevokeRunShares(
    RecordedRequest req,
    FakePurchaseFlowServer srv,
  ) {
    final runId = _segment(req, 2);
    if (!runs.containsKey(runId)) {
      return FakeReply(404, <String, dynamic>{
        'error': 'run_not_found',
        'message': '购物计划不存在或无权访问',
      });
    }
    final body = req.body;
    final list = runShares.putIfAbsent(runId, () => <Map<String, dynamic>>[]);
    final shareId = (body['share_id'] ?? '').toString().trim();
    final scope = (body['scope'] ?? '').toString().trim();
    final viewer = (body['viewer_id'] ?? '').toString().trim();
    final all = body['all'] == true || (shareId.isEmpty && scope.isEmpty);
    var revoked = 0;
    for (final s in list) {
      if (s['active'] != true) continue;
      final match = all ||
          (shareId.isNotEmpty && s['share_id'] == shareId) ||
          (shareId.isEmpty &&
              scope.isNotEmpty &&
              s['scope'] == scope &&
              (viewer.isEmpty || s['viewer_id'] == viewer));
      if (!match) continue;
      s['active'] = false;
      s['status'] = 'revoked';
      s['revoked_at'] = '2026-12-27T04:05:00.000Z';
      revoked++;
    }
    return FakeReply(200, <String, dynamic>{
      'run_id': runId,
      'shares': <Map<String, dynamic>>[
        for (final s in list) Map<String, dynamic>.from(s),
      ],
      'revoked_count': revoked,
    });
  }

  // ---------------------------------------------------------------------------
  // 默认实现：小票
  // ---------------------------------------------------------------------------

  FakeReply defaultListShopping(
    RecordedRequest req,
    FakePurchaseFlowServer srv,
  ) {
    return FakeReply(200, <String, dynamic>{
      'items': <Map<String, dynamic>>[
        for (final it in shoppingItems) Map<String, dynamic>.from(it),
      ],
      'next_offset': null,
    });
  }

  FakeReply defaultPreview(RecordedRequest req, FakePurchaseFlowServer srv) {
    final payload = Map<String, dynamic>.from(req.body)..remove('save_draft');
    final paid = (payload['paid_cents'] as num?)?.toInt() ?? 0;
    return FakeReply(200, <String, dynamic>{
      'ok': true,
      'issues': <dynamic>[],
      'warnings': <dynamic>[],
      'amounts': <String, dynamic>{
        'ok': true,
        'subtotal_cents': payload['subtotal_cents'],
        'discount_cents': payload['discount_cents'] ?? 0,
        'surcharge_cents': payload['surcharge_cents'] ?? 0,
        'paid_cents': paid,
        'expected_paid_cents': paid,
        'diff_cents': 0,
        'issues': <dynamic>[],
        'warnings': <dynamic>[],
      },
      'payload': payload,
      'payload_hash': canonicalJson(payload),
      'steps': <String>['transaction', 'shopping', 'pantry', 'prices'],
      'saved': false,
      'transaction_candidates': <dynamic>[],
      'pending_payment_events': <dynamic>[],
    });
  }

  List<String> _requestedSteps(Map<String, dynamic> body) {
    final raw = body['steps'];
    final out = <String>[
      if (raw is List)
        for (final s in raw)
          if (kPurchaseReceiptSteps.contains(s)) s.toString(),
    ];
    if (out.isEmpty) return List<String>.of(kPurchaseReceiptSteps);
    return out;
  }

  Map<String, Map<String, dynamic>> _mergeSteps(
    Map<String, dynamic>? existing,
    List<String> requested,
  ) {
    final prev = existing == null
        ? null
        : (existing['steps'] as Map<String, dynamic>);
    final out = <String, Map<String, dynamic>>{};
    for (final step in kPurchaseReceiptSteps) {
      final previous = prev == null
          ? null
          : Map<String, dynamic>.from(prev[step] as Map);
      final prevStatus = (previous?['status'] ?? 'pending').toString();
      if (prevStatus == 'ok' || prevStatus == 'undone') {
        out[step] = previous!;
        continue;
      }
      if (!requested.contains(step)) {
        out[step] = previous ?? _pendingStep();
        continue;
      }
      final shouldFail = failOnceSteps.remove(step);
      out[step] = <String, dynamic>{
        'status': shouldFail ? 'failed' : 'ok',
        'attempts': ((previous?['attempts'] as int?) ?? 0) + 1,
        'result': shouldFail
            ? <String, dynamic>{
                'ok': false,
                'action': 'failed',
                'status': 'failed',
                'count': 0,
                'ids': <String>[],
                'error': <String, dynamic>{
                  'code': 'step_failed',
                  'message': '模拟失败：$step',
                },
              }
            : _okResultFor(step),
        'error': shouldFail
            ? <String, dynamic>{'code': 'step_failed', 'message': '模拟失败：$step'}
            : null,
        'updated_at': _nowIso(),
      };
    }
    return out;
  }

  Map<String, dynamic> _pendingStep() => <String, dynamic>{
    'status': 'pending',
    'attempts': 0,
    'result': null,
    'error': null,
    'updated_at': null,
  };

  Map<String, dynamic> _okResultFor(String step) {
    final count = step == 'prices' ? 1 : 1;
    return <String, dynamic>{
      'ok': true,
      'action': step == 'shopping' ? 'linked' : 'created',
      'status': step == 'shopping' ? 'linked' : 'created',
      'count': count,
      'ids': <String>['$step-1'],
    };
  }

  Map<String, dynamic> _decorateReceipt({
    required Map<String, dynamic>? existing,
    required String rid,
    required Map<String, dynamic> payload,
    required Map<String, Map<String, dynamic>> steps,
    required int version,
    required bool idempotent,
  }) {
    final completed = <String>[
      for (final s in kPurchaseReceiptSteps)
        if (steps[s]!['status'] == 'ok') s,
    ];
    final failed = <String>[
      for (final s in kPurchaseReceiptSteps)
        if (steps[s]!['status'] == 'failed') s,
    ];
    final pending = <String>[
      for (final s in kPurchaseReceiptSteps)
        if (steps[s]!['status'] == 'pending') s,
    ];
    final undone = <String>[
      for (final s in kPurchaseReceiptSteps)
        if (steps[s]!['status'] == 'undone') s,
    ];
    final String status;
    if (failed.isEmpty && pending.isEmpty) {
      status = 'committed';
    } else if (completed.isEmpty) {
      status = 'draft';
    } else {
      status = 'partial';
    }
    final now = _nowIso();
    final created = existing?['created_at'] as String? ?? now;
    final paid = (payload['paid_cents'] as num?)?.toInt() ?? 0;
    return <String, dynamic>{
      'receipt_id': rid,
      'status': status,
      'version': version,
      'payload': payload,
      'amounts':
          existing?['amounts'] ??
          <String, dynamic>{
            'ok': true,
            'subtotal_cents': payload['subtotal_cents'],
            'discount_cents': payload['discount_cents'] ?? 0,
            'surcharge_cents': payload['surcharge_cents'] ?? 0,
            'paid_cents': paid,
            'expected_paid_cents': paid,
            'diff_cents': 0,
            'issues': <dynamic>[],
            'warnings': <dynamic>[],
          },
      'steps': steps,
      'completed_steps': completed,
      'pending_steps': pending,
      'failed_steps': failed,
      'undone_steps': undone,
      'txn_id': steps['transaction']?['status'] == 'ok' ? 'txn-1' : null,
      'run_id': payload['run_id'],
      'created_at': created,
      'updated_at': now,
      'committed_at': status == 'committed' ? now : existing?['committed_at'],
      'undone_at': null,
      'idempotent': idempotent,
    };
  }

  FakeReply defaultCommit(RecordedRequest req, FakePurchaseFlowServer srv) {
    final body = req.body;
    final rid = (body['receipt_id'] ?? '').toString().trim();
    if (rid.isEmpty) {
      return const FakeReply(400, <String, dynamic>{
        'error': 'invalid_receipt_id',
        'message': 'receipt_id 必填',
      });
    }
    final incoming = receiptPayloadOf(body);
    final hash = canonicalJson(incoming);
    final existing = receipts[rid];
    if (existing != null) {
      if (hash != _receiptHashes[rid]) {
        return FakeReply(409, <String, dynamic>{
          'error': 'receipt_payload_conflict',
          'message': '同一张小票号已保存了不同内容',
          'differences': diffFields(_storedPayloads[rid]!, incoming),
        });
      }
      if (existing['status'] == 'undone') {
        return const FakeReply(409, <String, dynamic>{
          'error': 'receipt_undone',
          'message': '小票已撤销',
        });
      }
      final steps = _mergeSteps(existing, _requestedSteps(body));
      final view = _decorateReceipt(
        existing: existing,
        rid: rid,
        payload: incoming,
        steps: steps,
        version: (existing['version'] as int) + 1,
        idempotent: true,
      );
      receipts[rid] = view;
      return FakeReply(200, view);
    }
    final steps = _mergeSteps(null, _requestedSteps(body));
    final view = _decorateReceipt(
      existing: null,
      rid: rid,
      payload: incoming,
      steps: steps,
      version: 1,
      idempotent: false,
    );
    _receiptHashes[rid] = hash;
    _storedPayloads[rid] = incoming;
    receipts[rid] = view;
    return FakeReply(201, view);
  }

  FakeReply defaultGetReceipt(RecordedRequest req, FakePurchaseFlowServer srv) {
    final id = _segment(req, 2);
    final r = receipts[id];
    if (r == null) {
      return FakeReply(404, <String, dynamic>{
        'error': 'receipt_not_found',
        'message': '小票不存在或无权访问',
      });
    }
    return FakeReply(200, Map<String, dynamic>.from(r));
  }

  FakeReply defaultUndoReceipt(
    RecordedRequest req,
    FakePurchaseFlowServer srv,
  ) {
    final id = _segment(req, 2);
    final r = receipts[id];
    if (r == null) {
      return FakeReply(404, <String, dynamic>{
        'error': 'receipt_not_found',
        'message': '小票不存在或无权访问',
      });
    }
    if (r['status'] == 'undone') {
      return FakeReply(200, <String, dynamic>{...r, 'idempotent': true});
    }
    final expected = req.body['expected_version'];
    if (expected is! int || expected != r['version']) {
      return FakeReply(409, <String, dynamic>{
        'error': 'version_conflict',
        'message': '小票版本已变化，请刷新后重试',
        'current_version': r['version'],
      });
    }
    final rawSteps = r['steps'] as Map<String, dynamic>;
    final steps = <String, dynamic>{};
    final undone = <String>[];
    for (final s in kPurchaseReceiptSteps) {
      final st = Map<String, dynamic>.from(rawSteps[s] as Map);
      if (st['status'] == 'ok') {
        st['status'] = 'undone';
      }
      if (st['status'] == 'undone') undone.add(s);
      steps[s] = st;
    }
    final now = _nowIso();
    final updated = <String, dynamic>{
      ...r,
      'status': 'undone',
      'version': (r['version'] as int) + 1,
      'steps': steps,
      'completed_steps': <String>[],
      'failed_steps': <String>[],
      'pending_steps': <String>[],
      'undone_steps': undone,
      'undone_at': now,
      'updated_at': now,
      'idempotent': false,
    };
    receipts[id] = updated;
    return FakeReply(200, updated);
  }

  // ---------------------------------------------------------------------------
  // 默认实现：购物计划
  // ---------------------------------------------------------------------------

  Map<String, dynamic> _summary(List<dynamic> items) {
    int count(String s) =>
        items.where((dynamic it) => it['status'] == s).length;
    return <String, dynamic>{
      'planned': count('planned'),
      'bought': count('bought'),
      'partial': count('partial'),
      'remaining': count('remaining'),
      'substitute': count('substitute'),
      'extra': count('extra'),
    };
  }

  FakeReply defaultCreateRun(RecordedRequest req, FakePurchaseFlowServer srv) {
    final body = req.body;
    final rawItems = (body['items'] as List?) ?? const <dynamic>[];
    if (rawItems.isEmpty) {
      return const FakeReply(400, <String, dynamic>{
        'error': 'invalid_payload',
        'message': 'items 至少需要一项',
      });
    }
    final runId = 'run-${++_seq}';
    final now = _nowIso();
    final items = <Map<String, dynamic>>[];
    final used = <String>{};
    var i = 0;
    for (final raw in rawItems) {
      final m = raw as Map;
      final shoppingId = (m['shopping_item_id'] ?? '').toString();
      final row = shoppingItems.firstWhere(
        (s) => s['id'] == shoppingId,
        orElse: () => <String, dynamic>{},
      );
      if (row.isEmpty) {
        return FakeReply(400, <String, dynamic>{
          'error': 'invalid_payload',
          'message': '购物项不存在或无权限：$shoppingId',
        });
      }
      if (!used.add(shoppingId)) {
        return const FakeReply(400, <String, dynamic>{
          'error': 'invalid_payload',
          'message': 'items 中 shopping_item_id 不能重复',
        });
      }
      final qtyText = (row['qty'] ?? '1').toString();
      final planned = _leadingNumber(qtyText) ?? 1;
      items.add(<String, dynamic>{
        'id': 'ri-$runId-${i++}',
        'kind': 'planned',
        'shopping_item_id': shoppingId,
        'title': (row['title'] ?? '').toString(),
        'qty_text': qtyText,
        'unit': row['unit']?.toString(),
        'planned_qty': planned,
        'purchased_qty': 0,
        'substitute_qty': 0,
        'remaining_qty': planned,
        'status': 'planned',
        'claim_released': false,
        'claimed_by': row['claimed_by'],
      });
    }
    final rawTitle = (body['title'] ?? '').toString().trim();
    final view = <String, dynamic>{
      'run_id': runId,
      'title': rawTitle.isEmpty ? '购物计划' : rawTitle,
      'status': 'open',
      'version': 1,
      'receipt_id': null,
      'items': items,
      'summary': _summary(items),
      'created_at': now,
      'updated_at': now,
      'matched_at': null,
      'undone_at': null,
    };
    runs[runId] = view;
    return FakeReply(201, view);
  }

  FakeReply defaultGetRun(RecordedRequest req, FakePurchaseFlowServer srv) {
    final id = _segment(req, 2);
    final run = runs[id];
    if (run == null) {
      return FakeReply(404, <String, dynamic>{
        'error': 'run_not_found',
        'message': '购物计划不存在或无权访问',
      });
    }
    return FakeReply(200, <String, dynamic>{
      ...run,
      'items': <Map<String, dynamic>>[
        for (final it in (run['items'] as List))
          Map<String, dynamic>.from(it as Map),
      ],
      'summary': Map<String, dynamic>.from(run['summary'] as Map),
    });
  }

  String _familyQty(Map<String, dynamic> it) {
    final unit = (it['unit'] ?? '').toString();
    String withUnit(num? q) => '${_fmtNum(q)}$unit';
    final qtyText = (it['qty_text'] ?? '').toString().trim();
    final status = it['status'];
    if (it['kind'] == 'extra') {
      return qtyText.isNotEmpty
          ? qtyText
          : withUnit(it['purchased_qty'] as num?);
    }
    if (status == 'bought') {
      return qtyText.isNotEmpty ? qtyText : withUnit(it['planned_qty'] as num?);
    }
    if (status == 'substitute') {
      return withUnit(it['substitute_qty'] as num?);
    }
    if (status == 'partial' ||
        status == 'remaining' ||
        status == 'planned' ||
        status == 'undone') {
      return withUnit(it['remaining_qty'] as num?);
    }
    return withUnit(it['remaining_qty'] as num?);
  }

  FakeReply defaultGetFamily(RecordedRequest req, FakePurchaseFlowServer srv) {
    final id = _segment(req, 2);
    final run = runs[id];
    if (run == null) {
      return FakeReply(404, <String, dynamic>{
        'error': 'run_not_found',
        'message': '购物计划不存在或无权访问',
      });
    }
    final items = <Map<String, dynamic>>[
      for (final raw in (run['items'] as List))
        <String, dynamic>{
          'title': (raw as Map)['title'],
          'qty': _familyQty(Map<String, dynamic>.from(raw)),
          'status': raw['status'],
        },
    ];
    return FakeReply(200, <String, dynamic>{
      'run_id': id,
      'title': run['title'],
      'status': run['status'],
      'items': items,
    });
  }

  num _lineQty(Map l) {
    final q = l['qty'];
    if (q is num) return q;
    return num.tryParse('${q ?? ''}') ?? 0;
  }

  FakeReply defaultMatch(RecordedRequest req, FakePurchaseFlowServer srv) {
    final runId = _segment(req, 2);
    final run = runs[runId];
    if (run == null) {
      return FakeReply(404, <String, dynamic>{
        'error': 'run_not_found',
        'message': '购物计划不存在或无权访问',
      });
    }
    final body = req.body;
    if (run['status'] == 'undone') {
      return FakeReply(409, <String, dynamic>{
        'error': 'run_undone',
        'message': '该购物计划已撤销，不能再提交匹配',
        'run_id': runId,
      });
    }
    if (run['status'] == 'matched') {
      return FakeReply(409, <String, dynamic>{
        'error': 'run_already_matched',
        'message': '该购物计划已提交过匹配且内容不同；如需重试请先撤销',
        'run_id': runId,
        'version': run['version'],
      });
    }
    final expected = body['expected_version'];
    if (expected is! int || expected != run['version']) {
      return FakeReply(409, <String, dynamic>{
        'error': 'version_conflict',
        'message': '购物计划版本已变化，请刷新后重试',
        'run_id': runId,
        'current_version': run['version'],
        'expected_version': expected,
      });
    }
    final rawLines = (body['lines'] as List?) ?? const <dynamic>[];
    final planned = <Map<String, dynamic>>[
      for (final raw in (run['items'] as List))
        if ((raw as Map)['kind'] == 'planned') Map<String, dynamic>.from(raw),
    ];
    final items = <Map<String, dynamic>>[];
    for (final p in planned) {
      final sid = p['shopping_item_id'];
      num bought = 0;
      num substitute = 0;
      for (final rawLine in rawLines) {
        final l = Map<String, dynamic>.from(rawLine as Map);
        final q = _lineQty(l);
        if (q <= 0) continue;
        if (l['shopping_item_id'] == sid &&
            (l['substitute_for_shopping_item_id'] ?? '').toString().isEmpty) {
          bought += q;
        } else if (l['substitute_for_shopping_item_id'] == sid) {
          substitute += q;
        }
      }
      final plannedQty = (p['planned_qty'] as num?) ?? 0;
      final updated = Map<String, dynamic>.from(p)
        ..['purchased_qty'] = bought
        ..['substitute_qty'] = substitute;
      if (bought <= 0 && substitute > 0) {
        updated['remaining_qty'] = 0;
        updated['status'] = 'substitute';
      } else if (bought > 0 || substitute > 0) {
        final remaining = plannedQty - bought - substitute;
        updated['remaining_qty'] = remaining > 0 ? remaining : 0;
        updated['status'] = remaining <= 0 ? 'bought' : 'partial';
      } else {
        updated['remaining_qty'] = plannedQty;
        updated['status'] = plannedQty <= 0 ? 'bought' : 'remaining';
      }
      items.add(updated);
    }
    var extraIndex = 0;
    for (final rawLine in rawLines) {
      final l = Map<String, dynamic>.from(rawLine as Map);
      final hasShopping = (l['shopping_item_id'] ?? '').toString().isNotEmpty;
      final hasSub = (l['substitute_for_shopping_item_id'] ?? '')
          .toString()
          .isNotEmpty;
      if (hasShopping || hasSub) continue;
      final q = _lineQty(l);
      if (q <= 0) continue;
      final title = (l['title'] ?? '').toString().trim();
      items.add(<String, dynamic>{
        'id': 'ri-extra-${extraIndex++}',
        'kind': 'extra',
        'shopping_item_id': null,
        'title': title.isEmpty ? '临时加购' : title,
        'qty_text': _fmtNum(q),
        'unit': null,
        'planned_qty': 0,
        'purchased_qty': q,
        'substitute_qty': 0,
        'remaining_qty': 0,
        'status': 'extra',
        'claim_released': false,
        'claimed_by': null,
      });
    }
    final now = _nowIso();
    final updatedRun = Map<String, dynamic>.from(run)
      ..['status'] = 'matched'
      ..['version'] = (run['version'] as int) + 1
      ..['items'] = items
      ..['summary'] = _summary(items)
      ..['receipt_id'] = body['receipt_id'] ?? run['receipt_id']
      ..['matched_at'] = now
      ..['updated_at'] = now;
    runs[runId] = updatedRun;
    // 真实服务端这里不返回 title。
    return FakeReply(200, <String, dynamic>{
      'run_id': runId,
      'receipt_id': updatedRun['receipt_id'],
      'version': updatedRun['version'],
      'idempotent': false,
      'status': 'matched',
      'items': items,
      'summary': updatedRun['summary'],
    });
  }

  FakeReply defaultUndoRun(RecordedRequest req, FakePurchaseFlowServer srv) {
    final runId = _segment(req, 2);
    final run = runs[runId];
    if (run == null) {
      return FakeReply(404, <String, dynamic>{
        'error': 'run_not_found',
        'message': '购物计划不存在或无权访问',
      });
    }
    if (run['status'] == 'undone') {
      return FakeReply(200, <String, dynamic>{...run, 'idempotent': true});
    }
    final expected = req.body['expected_version'];
    if (expected is! int || expected != run['version']) {
      return FakeReply(409, <String, dynamic>{
        'error': 'version_conflict',
        'message': '购物计划版本已变化，请刷新后重试',
        'run_id': runId,
        'current_version': run['version'],
      });
    }
    final now = _nowIso();
    final updated = <String, dynamic>{
      ...run,
      'status': 'undone',
      'version': (run['version'] as int) + 1,
      'undone_at': now,
      'updated_at': now,
    };
    runs[runId] = updated;
    return FakeReply(200, <String, dynamic>{...updated, 'idempotent': false});
  }
}

/// 在 flutter_test 里放开对环回 HTTP 的拦截。返回的值用于恢复。
HttpOverrides? openHttpForTest() {
  final previous = HttpOverrides.current;
  HttpOverrides.global = null;
  return previous;
}

void restoreHttpForTest(HttpOverrides? previous) {
  HttpOverrides.global = previous;
}
