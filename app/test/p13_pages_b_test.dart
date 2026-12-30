import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/fixed_costs_page.dart';
import 'package:lifeos_app/pages/handoffs_page.dart';
import 'package:lifeos_app/pages/reconcile_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 假 API 客户端：只实现 v1.7 新增的四个方法，不触网。
class _FakeClient extends LifeOsApiClient {
  _FakeClient() : super(baseUrl: 'http://fake.local', apiKey: 'test-key');

  Future<Map<String, dynamic>> Function()? reconcile;
  Future<Map<String, dynamic>> Function(int days)? upcoming;
  Future<Map<String, dynamic>> Function(Map<String, dynamic> args)? create;
  Future<Map<String, dynamic>> Function(String id, String action, int version)?
      respond;
  Future<Map<String, dynamic>> Function(Map<String, dynamic> args)? adjust;
  Future<Map<String, dynamic>> Function(
    String id,
    int? amountCents,
    Map<String, dynamic>? association,
  )?
  resolvePayment;
  Future<Map<String, dynamic>> Function(String id)? ignorePayment;
  Future<Map<String, dynamic>> Function(String id)? confirmTxn;
  Future<Map<String, dynamic>> Function(String resource, String id)? remove;
  Future<Map<String, dynamic>> Function(
    String keep,
    List<String> remove,
    Map<String, String>? expectedVersions,
  )?
  mergeRows;
  Future<Map<String, dynamic>> Function(String id)? restoreRow;

  int reconcileCalls = 0;
  final List<int> requestedDays = <int>[];
  final List<Map<String, dynamic>> createCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> respondCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> adjustCalls = <Map<String, dynamic>>[];
  final List<Map<String, dynamic>> resolveCalls = <Map<String, dynamic>>[];
  final List<String> ignoreCalls = <String>[];
  final List<String> confirmCalls = <String>[];
  final List<String> deleteCalls = <String>[];
  final List<Map<String, dynamic>> mergeCalls = <Map<String, dynamic>>[];
  final List<String> restoreCalls = <String>[];

  @override
  Future<Map<String, dynamic>> getReconcileToday() {
    reconcileCalls++;
    final h = reconcile;
    if (h != null) return h();
    return Future<Map<String, dynamic>>.value(<String, dynamic>{
      'date': '2026-12-20',
      'items': <dynamic>[],
      'needs_me_count': 0,
      'retrying_count': 0,
    });
  }

  @override
  Future<Map<String, dynamic>> getFixedCostsUpcoming({int days = 30}) {
    requestedDays.add(days);
    final h = upcoming;
    if (h != null) return h(days);
    return Future<Map<String, dynamic>>.value(<String, dynamic>{
      'days': days,
      'items': <dynamic>[],
      'summary': <String, dynamic>{
        'expected_total': 0,
        'charged_total': 0,
        'overdue_count': 0,
      },
    });
  }

  @override
  Future<Map<String, dynamic>> createTaskHandoff({
    required String assigneeId,
    required String title,
    String? note,
    String? sourceType,
    String? sourceId,
    String? dueDate,
  }) async {
    final args = <String, dynamic>{
      'assigneeId': assigneeId,
      'title': title,
      'note': note,
      'sourceType': sourceType,
      'sourceId': sourceId,
      'dueDate': dueDate,
    };
    createCalls.add(args);
    final h = create;
    if (h != null) return h(args);
    return <String, dynamic>{
      'row': <String, dynamic>{
        'id': 'new-handoff',
        'title': title,
        'assignee_id': assigneeId,
        'status': 'offered',
        'version': 1,
      },
    };
  }

  @override
  Future<Map<String, dynamic>> respondTaskHandoff(
    String id,
    String action,
    int expectedVersion,
  ) async {
    final call = <String, dynamic>{
      'id': id,
      'action': action,
      'version': expectedVersion,
    };
    respondCalls.add(call);
    final h = respond;
    if (h != null) return h(id, action, expectedVersion);
    return <String, dynamic>{
      'row': <String, dynamic>{
        'id': id,
        'version': expectedVersion + 1,
        'status': 'accepted',
      },
    };
  }

  @override
  Future<Map<String, dynamic>> adjustFixedCost({
    required String key,
    required String action,
    double? amount,
    required int expectedVersion,
    String? idempotencyKey,
  }) async {
    final args = <String, dynamic>{
      'key': key,
      'action': action,
      'amount': amount,
      'expectedVersion': expectedVersion,
      'idempotencyKey': idempotencyKey,
    };
    adjustCalls.add(args);
    final h = adjust;
    if (h != null) return h(args);
    return <String, dynamic>{
      'adjustment': <String, dynamic>{'key': key},
      'replayed': false,
    };
  }

  @override
  Future<Map<String, dynamic>> resolvePaymentEvent(
    String id, {
    int? amountCents,
    Map<String, dynamic>? association,
  }) async {
    resolveCalls.add(<String, dynamic>{
      'id': id,
      'amountCents': amountCents,
      'association': association,
    });
    final h = resolvePayment;
    if (h != null) return h(id, amountCents, association);
    return <String, dynamic>{'ok': true};
  }

  @override
  Future<Map<String, dynamic>> ignorePaymentEvent(String id) async {
    ignoreCalls.add(id);
    final h = ignorePayment;
    if (h != null) return h(id);
    return <String, dynamic>{'ok': true};
  }

  @override
  Future<Map<String, dynamic>> confirmPendingTransaction(String id) async {
    confirmCalls.add(id);
    final h = confirmTxn;
    if (h != null) return h(id);
    return <String, dynamic>{
      'row': <String, dynamic>{'id': id},
    };
  }

  @override
  Future<Map<String, dynamic>> deleteResource(
    String resource,
    String id,
  ) async {
    deleteCalls.add('$resource:$id');
    final h = remove;
    if (h != null) return h(resource, id);
    return <String, dynamic>{'ok': true};
  }

  @override
  Future<Map<String, dynamic>> mergeLedgerRows(
    String keep,
    List<String> remove, {
    Map<String, String>? expectedVersions,
  }) async {
    mergeCalls.add(<String, dynamic>{
      'keep': keep,
      'remove': List<String>.from(remove),
      'expected_versions': expectedVersions,
    });
    final h = mergeRows;
    if (h != null) return h(keep, remove, expectedVersions);
    return <String, dynamic>{'ok': true, 'kept_id': keep, 'removed_ids': remove};
  }

  @override
  Future<Map<String, dynamic>> restoreLedgerRow(String id) async {
    restoreCalls.add(id);
    final h = restoreRow;
    if (h != null) return h(id);
    return <String, dynamic>{'ok': true, 'restored_id': id};
  }
}

/// 假 AppState：只记录 syncResource，不触网，也不读写缓存。
class _FakeState extends AppState {
  final List<String> synced = <String>[];

  _FakeState({
    String meId = 'm1',
    String meName = '小明',
    List<Map<String, dynamic>>? members,
    List<Map<String, dynamic>>? handoffs,
    List<Map<String, dynamic>>? todos,
    List<Map<String, dynamic>>? transactions,
  }) {
    currentMember = <String, dynamic>{'id': meId, 'name': meName, 'role': 'admin'};
    familyMembers = members ??
        <Map<String, dynamic>>[
          <String, dynamic>{'id': 'm1', 'name': meName},
          <String, dynamic>{'id': 'm2', 'name': '小红'},
          <String, dynamic>{'id': 'm3', 'name': '小刚'},
        ];
    taskHandoffs = handoffs ?? <Map<String, dynamic>>[];
    this.todos = todos ?? <Map<String, dynamic>>[];
    this.transactions = transactions ?? <Map<String, dynamic>>[];
  }

  /// 视为已配置服务器：页面会据此在刷新时调用 [syncResource]。
  @override
  bool get isConfigured => true;

  @override
  Future<void> syncResource(String resource) async {
    synced.add(resource);
  }
}

Widget _wrap(Widget child) {
  return MaterialApp(
    theme: ThemeData(colorSchemeSeed: const Color(0xFF2563EB)),
    home: child,
  );
}

String _ymd(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

Map<String, dynamic> _row({
  required String id,
  required String owner,
  required String assignee,
  required String title,
  String status = 'offered',
  String sourceType = 'todo',
  String? sourceId,
  String? note,
  String? dueDate,
  String? acceptedBy,
  String? receiptNo,
  int version = 1,
  String createdAt = '2026-12-19T08:00:00.000',
}) {
  return <String, dynamic>{
    'id': id,
    'owner_id': owner,
    'assignee_id': assignee,
    'title': title,
    'note': note,
    'source_type': sourceType,
    'source_id': sourceId,
    'due_date': dueDate,
    'status': status,
    'version': version,
    'accepted_by': acceptedBy,
    'receipt_no': receiptNo,
    'responded_at': null,
    'created_at': createdAt,
    'updated_at': createdAt,
    'deleted_at': null,
    'change_seq': 1,
  };
}

/// 用较高的测试视口跑 `testWidgets`：避免 ListView 懒加载把下半部分卡片挡在
/// 缓存区外，让分组/徽标/按钮等 finder 一次可见（真实设备上列表照常滚动）。
///
/// 注意：视口只能在 `testWidgets` 的运行上下文里设置（`inTest == true`）。
/// 放在 `main()` 顶层的 `setUp/tearDown` 里调用 `binding.setSurfaceSize` 会触发
/// `'inTest': is not true` 断言；这里改用 `tester.view.physicalSize` +
/// `devicePixelRatio = 1.0`（逻辑尺寸即 800×2000），并用 `addTearDown` 复位，
/// 与 Flutter 官方测试写法一致，且不会影响同文件里的普通 `test(...)` 用例。
void _tallTestWidgets(
  String description,
  Future<void> Function(WidgetTester tester) body,
) {
  testWidgets(description, (tester) async {
    tester.view.physicalSize = const Size(800, 2000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await body(tester);
  });
}

void main() {
  // ---------------------------------------------------------------------------
  // ApiException / 409 结构化解析
  // ---------------------------------------------------------------------------
  group('api_client v1.7 错误解析', () {
    test('apiExceptionFromResponse 保留 409 的 error / row / body', () {
      final e = apiExceptionFromResponse(409, <String, dynamic>{
        'error': 'version_conflict',
        'message': '交接已被更新',
        'row': <String, dynamic>{'id': 'h1', 'version': 2},
      });
      expect(e.statusCode, 409);
      expect(e.code, 'version_conflict');
      expect(e.message, '交接已被更新');
      expect(e.row, isNotNull);
      expect(e.row!['id'], 'h1');
      expect(e.row!['version'], 2);
      expect(e.body!['error'], 'version_conflict');
      expect(e.toString(), contains('version_conflict'));
      expect(e.toString(), contains('交接已被更新'));
      expect(e, isA<ApiException>());
    });

    test('无 message 时回退 error；无 row/error 时保持旧行为且 code/row 为 null', () {
      final dup = apiExceptionFromResponse(409, <String, dynamic>{
        'error': 'duplicate',
        'row': <String, dynamic>{'id': 'h-old', 'status': 'offered'},
      });
      expect(dup.code, 'duplicate');
      expect(dup.message, 'duplicate');
      expect(dup.row!['id'], 'h-old');

      final plain = apiExceptionFromResponse(500, <String, dynamic>{});
      expect(plain.statusCode, 500);
      expect(plain.message, '请求失败');
      expect(plain.code, isNull);
      expect(plain.row, isNull);

      // 旧构造方式仍可用（向后兼容）。
      final legacy = ApiException(400, '参数错误');
      expect(legacy.statusCode, 400);
      expect(legacy.message, '参数错误');
      expect(legacy.code, isNull);
      expect(legacy.row, isNull);
      expect(legacy.toString(), 'HTTP 400: 参数错误');
    });

    test('真实 HTTP 409：respondTaskHandoff 抛出带 code/row 的 ApiException，请求带鉴权与版本', () async {
      final previous = HttpOverrides.current;
      HttpOverrides.global = null;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      String? seenMethod;
      String? seenPath;
      String? seenKey;
      String? seenBody;
      server.listen((HttpRequest req) async {
        seenMethod = req.method;
        seenPath = req.uri.path;
        seenKey = req.headers.value('x-api-key');
        seenBody = await utf8.decoder.bind(req).join();
        req.response.statusCode = 409;
        req.response.headers.contentType = ContentType.json;
        req.response.write(
          jsonEncode(<String, dynamic>{
            'error': 'version_conflict',
            'message': '已被他人更新',
            'row': <String, dynamic>{
              'id': 'h9',
              'version': 4,
              'status': 'accepted',
            },
          }),
        );
        await req.response.close();
      });
      try {
        final client = LifeOsApiClient(
          baseUrl: 'http://127.0.0.1:${server.port}',
          apiKey: 'secret-key',
        );
        ApiException? caught;
        try {
          await client.respondTaskHandoff('h9', 'accept', 3);
        } on ApiException catch (e) {
          caught = e;
        }
        expect(caught, isNotNull);
        expect(caught!.statusCode, 409);
        expect(caught.code, 'version_conflict');
        expect(caught.message, '已被他人更新');
        expect(caught.row!['version'], 4);
        expect(caught.row!['status'], 'accepted');
        expect(seenMethod, 'POST');
        expect(seenPath, '/api/task-handoffs/h9/respond');
        expect(seenKey, 'secret-key');
        final sent = jsonDecode(seenBody!) as Map<String, dynamic>;
        expect(sent['action'], 'accept');
        expect(sent['expected_version'], 3);
      } finally {
        await server.close(force: true);
        HttpOverrides.global = previous;
      }
    });
  });

  // ---------------------------------------------------------------------------
  // HandoffsPage
  // ---------------------------------------------------------------------------
  group('HandoffsPage 家庭任务交接', () {
    _tallTestWidgets('空态渲染 + 无参/无 state 也可渲染不崩溃', (tester) async {
      final state = _FakeState();
      final client = _FakeClient();
      await tester.pumpWidget(_wrap(HandoffsPage(state: state, client: client)));
      await tester.pumpAndSettle();

      expect(find.text('家庭任务交接'), findsOneWidget);
      expect(find.text('暂无交接事项'), findsOneWidget);
      expect(find.byKey(const Key('handoffs_fab')), findsOneWidget);
      expect(find.text('发起交接'), findsWidgets);
      expect(state.synced, contains('task-handoffs'));

      // 无参构造（兜底 AppState.activeInstance）也可渲染。
      await tester.pumpWidget(const MaterialApp(home: HandoffsPage()));
      await tester.pumpAndSettle();
      expect(find.text('暂无交接事项'), findsOneWidget);
    });

    _tallTestWidgets('五个状态分组、角色按钮、过期红字提示与回执号', (tester) async {
      final state = _FakeState(
        handoffs: <Map<String, dynamic>>[
          _row(
            id: 'h1',
            owner: 'm2',
            assignee: 'm1',
            title: '接孩子放学',
            note: '幼儿园门口等',
            dueDate: '2020-01-01',
            version: 2,
          ),
          _row(
            id: 'h2',
            owner: 'm1',
            assignee: 'm2',
            title: '倒垃圾',
            note: '晚饭后',
            sourceType: 'manual',
            version: 5,
          ),
          _row(
            id: 'h3',
            owner: 'm1',
            assignee: 'm2',
            title: '取快递',
            status: 'accepted',
            acceptedBy: 'm2',
            version: 3,
          ),
          _row(
            id: 'h4',
            owner: 'm2',
            assignee: 'm1',
            title: '交水电费',
            status: 'completed',
            acceptedBy: 'm1',
            receiptNo: 'RC-2026-001',
            version: 4,
          ),
          _row(
            id: 'h5',
            owner: 'm1',
            assignee: 'm2',
            title: '修水龙头',
            status: 'declined',
            version: 2,
          ),
          _row(
            id: 'h6',
            owner: 'm1',
            assignee: 'm2',
            title: '擦窗户',
            status: 'withdrawn',
            version: 2,
          ),
          // 已删除行不展示。
          <String, dynamic>{
            ..._row(id: 'h7', owner: 'm1', assignee: 'm2', title: '已删除任务'),
            'deleted_at': '2026-12-20T00:00:00.000',
          },
        ],
      );
      final client = _FakeClient();
      await tester.pumpWidget(_wrap(HandoffsPage(state: state, client: client)));
      await tester.pumpAndSettle();

      // 标题、备注、成员映射。
      expect(find.text('接孩子放学'), findsOneWidget);
      expect(find.text('幼儿园门口等'), findsOneWidget);
      // h1（待接手）与 h4（已完成）都是小红发起、小明接手。
      expect(find.textContaining('发起人：小红  ·  接手人：小明'), findsNWidgets(2));
      expect(find.textContaining('发起人：小明  ·  接手人：小红'), findsWidgets);
      expect(find.text('已删除任务'), findsNothing);

      // 五个状态分组标题 + 状态徽标（各出现至少一次）。
      for (final label in <String>['待接手', '已接手', '已完成', '已拒绝', '已撤回']) {
        expect(find.text(label), findsWidgets, reason: '缺少状态 $label');
      }
      expect(find.textContaining('共 6 条'), findsOneWidget);

      // 过期红字、来源与回执号。
      expect(find.textContaining('已逾期'), findsOneWidget);
      final overdueText = tester.widget<Text>(
        find.textContaining('截止：2020-01-01'),
      );
      expect(overdueText.style?.color, isNotNull);
      expect(find.textContaining('来源：手动发起'), findsOneWidget);
      expect(find.textContaining('回执号：RC-2026-001'), findsOneWidget);

      // 按钮按角色/状态出现。
      expect(find.byKey(const Key('handoff_accept_h1')), findsOneWidget);
      expect(find.byKey(const Key('handoff_decline_h1')), findsOneWidget);
      expect(find.byKey(const Key('handoff_withdraw_h1')), findsNothing);
      expect(find.byKey(const Key('handoff_withdraw_h2')), findsOneWidget);
      expect(find.byKey(const Key('handoff_accept_h2')), findsNothing);
      expect(find.byKey(const Key('handoff_complete_h3')), findsOneWidget);
      expect(find.byKey(const Key('handoff_withdraw_h3')), findsNothing);
      for (final id in <String>['h4', 'h5', 'h6']) {
        expect(find.byKey(Key('handoff_accept_$id')), findsNothing);
        expect(find.byKey(Key('handoff_decline_$id')), findsNothing);
        expect(find.byKey(Key('handoff_withdraw_$id')), findsNothing);
        expect(find.byKey(Key('handoff_complete_$id')), findsNothing);
      }

      // 筛选：我发起的 → 只剩 owner=m1 的 4 条。
      await tester.tap(find.byKey(const Key('handoffs_filter_sent')));
      await tester.pumpAndSettle();
      expect(find.textContaining('共 4 条'), findsOneWidget);
      expect(find.text('接孩子放学'), findsNothing);
      expect(find.text('倒垃圾'), findsOneWidget);

      // 筛选：我收到的 → 只剩 assignee=m1 的 2 条。
      await tester.tap(find.byKey(const Key('handoffs_filter_received')));
      await tester.pumpAndSettle();
      expect(find.textContaining('共 2 条'), findsOneWidget);
      expect(find.text('交水电费'), findsOneWidget);
      expect(find.text('接孩子放学'), findsOneWidget);
      expect(find.text('倒垃圾'), findsNothing);
    });

    _tallTestWidgets('接受成功：携带 expected_version，成功后 SnackBar 并 syncResource 刷新', (tester) async {
      final state = _FakeState(
        handoffs: <Map<String, dynamic>>[
          _row(id: 'h1', owner: 'm2', assignee: 'm1', title: '接孩子', version: 7),
        ],
      );
      final client = _FakeClient();
      await tester.pumpWidget(_wrap(HandoffsPage(state: state, client: client)));
      await tester.pumpAndSettle();
      expect(state.synced.where((r) => r == 'task-handoffs').length, 1);

      await tester.tap(find.byKey(const Key('handoff_accept_h1')));
      await tester.pumpAndSettle();

      expect(client.respondCalls, hasLength(1));
      expect(client.respondCalls.single['id'], 'h1');
      expect(client.respondCalls.single['action'], 'accept');
      expect(client.respondCalls.single['version'], 7);
      expect(find.text('已接受交接'), findsOneWidget);
      expect(state.synced.where((r) => r == 'task-handoffs').length, 2);

      // 让 SnackBar 计时器结束，避免 pending timer。
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    _tallTestWidgets('version_conflict 409：提示「已被他人更新」并刷新最新状态', (tester) async {
      final state = _FakeState(
        handoffs: <Map<String, dynamic>>[
          _row(id: 'h1', owner: 'm2', assignee: 'm1', title: '接孩子', version: 2),
        ],
      );
      final client = _FakeClient();
      client.respond = (id, action, version) async {
        throw ApiException(
          409,
          '版本冲突',
          code: 'version_conflict',
          row: <String, dynamic>{'id': id, 'version': version + 1},
        );
      };
      await tester.pumpWidget(_wrap(HandoffsPage(state: state, client: client)));
      await tester.pumpAndSettle();
      final before = state.synced.where((r) => r == 'task-handoffs').length;

      await tester.tap(find.byKey(const Key('handoff_decline_h1')));
      await tester.pumpAndSettle();

      expect(client.respondCalls.single['action'], 'decline');
      expect(client.respondCalls.single['version'], 2);
      expect(find.textContaining('已被他人更新'), findsOneWidget);
      expect(state.synced.where((r) => r == 'task-handoffs').length, before + 1);
      // 页面仍可继续渲染（未被异常打断）。
      expect(find.text('接孩子'), findsOneWidget);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    _tallTestWidgets('403 等失败展示服务端消息；成功后刷新列表', (tester) async {
      final state = _FakeState(
        handoffs: <Map<String, dynamic>>[
          _row(id: 'h2', owner: 'm1', assignee: 'm2', title: '倒垃圾', version: 1),
        ],
      );
      final client = _FakeClient();
      final completer = Completer<Map<String, dynamic>>();
      final state2 = _FakeState(
        handoffs: <Map<String, dynamic>>[
          _row(id: 'h1', owner: 'm2', assignee: 'm1', title: '接孩子', version: 3),
        ],
      );
      client.respond = (id, action, version) {
        if (action == 'withdraw') {
          throw ApiException(403, '只有发起人可以撤回', code: 'forbidden');
        }
        return completer.future;
      };
      // 403 撤回
      await tester.pumpWidget(_wrap(HandoffsPage(state: state, client: client)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('handoff_withdraw_h2')));
      await tester.pumpAndSettle();
      expect(find.text('只有发起人可以撤回'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();

      // 操作中 _busy 防重复：请求未完成时按钮禁用，再点不发第二次。
      client.respond = (id, action, version) => completer.future;
      // 换 key 强制重建 State，让页面绑定到 state2（含可接受的 h1）。
      await tester.pumpWidget(
        _wrap(HandoffsPage(key: UniqueKey(), state: state2, client: client)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('handoff_accept_h1')));
      await tester.pump();
      expect(client.respondCalls.where((c) => c['id'] == 'h1').length, 1);
      final acceptButton = tester.widget<FilledButton>(
        find.byKey(const Key('handoff_accept_h1')),
      );
      expect(acceptButton.onPressed, isNull);
      await tester.tap(
        find.byKey(const Key('handoff_accept_h1')),
        warnIfMissed: false,
      );
      await tester.pump();
      expect(client.respondCalls.where((c) => c['id'] == 'h1').length, 1);

      completer.complete(<String, dynamic>{
        'row': <String, dynamic>{'id': 'h1', 'version': 4, 'status': 'accepted'},
      });
      await tester.pumpAndSettle();
      expect(find.text('已接受交接'), findsOneWidget);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    _tallTestWidgets('发起交接弹窗：必填校验、下拉映射、成功提交 source_type/manual 与 due_date', (tester) async {
      final state = _FakeState(
        todos: <Map<String, dynamic>>[
          <String, dynamic>{
            'id': 't1',
            'title': '买菜',
            'is_completed': 0,
            'due_date': '2026-12-25',
          },
          <String, dynamic>{
            'id': 't2',
            'title': '已完成的事',
            'is_completed': 1,
          },
          <String, dynamic>{
            'id': 't3',
            'title': '已删除的事',
            'is_completed': 0,
            'deleted_at': '2026-12-19T00:00:00.000',
          },
        ],
      );
      final client = _FakeClient();
      await tester.pumpWidget(_wrap(HandoffsPage(state: state, client: client)));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('handoffs_fab')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('handoff_title_field')), findsOneWidget);

      // 必填校验：空标题。
      await tester.ensureVisible(find.byKey(const Key('handoff_submit_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('handoff_submit_button')));
      await tester.pump();
      expect(find.text('请填写任务标题'), findsOneWidget);
      expect(client.createCalls, isEmpty);

      // 来源下拉只包含未完成、未删除的待办 + 手动填写；选待办自动带出标题与截止日期。
      await tester.tap(find.byKey(const Key('handoff_source_dropdown')));
      await tester.pumpAndSettle();
      expect(find.text('已完成的事'), findsNothing);
      expect(find.text('已删除的事'), findsNothing);
      expect(find.text('手动填写'), findsWidgets);
      await tester.tap(find.text('买菜').last);
      await tester.pumpAndSettle();
      final titleField = tester.widget<TextField>(
        find.byKey(const Key('handoff_title_field')),
      );
      expect(titleField.controller?.text, '买菜');
      expect(find.textContaining('2026-12-25'), findsOneWidget);

      // 未选接手成员 → 校验提示。
      await tester.ensureVisible(find.byKey(const Key('handoff_submit_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('handoff_submit_button')));
      await tester.pump();
      expect(find.text('请选择接手成员'), findsOneWidget);
      expect(client.createCalls, isEmpty);

      // 选接手成员（排除自己：只有小红、小刚）。
      await tester.tap(find.byKey(const Key('handoff_assignee_dropdown')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('小红').last);
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const Key('handoff_note_field')),
        '记得买有机的',
      );
      await tester.ensureVisible(find.byKey(const Key('handoff_submit_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('handoff_submit_button')));
      await tester.pumpAndSettle();

      expect(client.createCalls, hasLength(1));
      final call = client.createCalls.single;
      expect(call['assigneeId'], 'm2');
      expect(call['title'], '买菜');
      expect(call['note'], '记得买有机的');
      expect(call['sourceType'], 'todo');
      expect(call['sourceId'], 't1');
      expect(call['dueDate'], '2026-12-25');
      expect(find.text('已发起交接'), findsOneWidget);
      expect(state.synced.where((r) => r == 'task-handoffs').length, 2);
      // 弹窗已关闭。
      expect(find.byKey(const Key('handoff_submit_button')), findsNothing);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    _tallTestWidgets('发起交接 409 duplicate：表单内提示「该任务已存在待处理的交接」且不关闭弹窗', (tester) async {
      final state = _FakeState();
      final client = _FakeClient();
      client.create = (args) async {
        throw ApiException(
          409,
          '该来源已存在待处理交接',
          code: 'duplicate',
          row: <String, dynamic>{'id': 'existing', 'status': 'offered'},
        );
      };
      await tester.pumpWidget(_wrap(HandoffsPage(state: state, client: client)));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('handoffs_fab')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('handoff_title_field')),
        '接孩子',
      );
      await tester.tap(find.byKey(const Key('handoff_assignee_dropdown')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('小刚').last);
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('handoff_submit_button')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('handoff_submit_button')));
      await tester.pumpAndSettle();

      expect(client.createCalls, hasLength(1));
      expect(client.createCalls.single['sourceType'], 'manual');
      expect(client.createCalls.single['sourceId'], isNull);
      expect(client.createCalls.single['dueDate'], isNull);
      expect(client.createCalls.single['assigneeId'], 'm3');
      expect(find.text('该任务已存在待处理的交接'), findsOneWidget);
      expect(find.byKey(const Key('handoff_submit_button')), findsOneWidget);
      expect(find.text('已发起交接'), findsNothing);
    });
  });

  // ---------------------------------------------------------------------------
  // ReconcilePage
  // ---------------------------------------------------------------------------
  group('ReconcilePage 今日待核对', () {
    _tallTestWidgets('加载中 → 空态「今天没有需要核对的账」', (tester) async {
      final completer = Completer<Map<String, dynamic>>();
      final client = _FakeClient()..reconcile = () => completer.future;
      final state = _FakeState();
      await tester.pumpWidget(_wrap(ReconcilePage(state: state, client: client)));
      await tester.pump();

      expect(find.text('今日待核对'), findsOneWidget);
      expect(find.byKey(const Key('reconcile_loading')), findsOneWidget);
      expect(client.reconcileCalls, 1);

      completer.complete(<String, dynamic>{
        'date': '2026-12-20',
        'items': <dynamic>[],
        'needs_me_count': 0,
        'retrying_count': 0,
      });
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('reconcile_empty')), findsOneWidget);
      expect(find.text('今天没有需要核对的账'), findsOneWidget);
      expect(find.text('需要我处理'), findsNothing);
      expect(find.text('系统重试中'), findsNothing);
    });

    _tallTestWidgets('错误态展示重试按钮，点击重试后恢复空态', (tester) async {
      var calls = 0;
      final client = _FakeClient();
      client.reconcile = () async {
        calls++;
        if (calls == 1) {
          throw ApiException(500, '服务暂不可用', code: 'internal');
        }
        return <String, dynamic>{
          'date': '2026-12-20',
          'items': <dynamic>[],
        };
      };
      final state = _FakeState();
      await tester.pumpWidget(_wrap(ReconcilePage(state: state, client: client)));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('reconcile_error')), findsOneWidget);
      expect(find.text('核对结果加载失败'), findsOneWidget);
      expect(find.text('服务暂不可用'), findsOneWidget);
      expect(find.byKey(const Key('reconcile_retry_button')), findsOneWidget);

      await tester.tap(find.byKey(const Key('reconcile_retry_button')));
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(find.byKey(const Key('reconcile_empty')), findsOneWidget);
    });

    _tallTestWidgets('合并展示：需要我处理 / 系统重试中、金额格式、中文标签与本机发件箱', (tester) async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final state = _FakeState();
      // 本机 pending 发件箱条目 → 并入系统重试中。
      await state.outbox.enqueueUpsert('todos', 't-out', <String, dynamic>{
        'title': '买牛奶',
      });
      expect(state.outbox.pendingCount, 1);

      final client = _FakeClient();
      client.reconcile = () async => <String, dynamic>{
        'date': '2026-12-20',
        // 旧版/精简响应：只有稳定 key（payment_event:1 / transaction:2），没有 source_id。
        // reconcile_cards 会从 key 前缀补全出事件/流水 ID 与统一卡片做去重；回归要求
        // 同一条只渲染一次（旧列表已渲染时，统一面板的 extra 卡必须被覆盖过滤）。
        'items': <dynamic>[
          <String, dynamic>{
            'key': 'payment_event:1',
            'kind': 'payment_pending',
            'title': '便利店',
            'detail': '支付收件箱：待补金额后入账',
            'occurred_at': '2026-12-20T08:00:00',
            'status': 'needs_me',
          },
          <String, dynamic>{
            'key': 'transaction:2',
            'kind': 'duplicate_suspect',
            'title': '疑似重复：超市',
            'amount': 1234.5,
            'detail': '疑似重复：超市',
            'occurred_at': '2026-12-19T12:00:00',
            'status': 'needs_me',
          },
          <String, dynamic>{
            'key': 'payment_event:3',
            'kind': 'payment_retry',
            'title': '地铁',
            'amount': 6,
            'occurred_at': '2026-12-20T07:30:00',
            'status': 'system_retrying',
          },
        ],
        'needs_me_count': 2,
        'retrying_count': 0,
      };
      await tester.pumpWidget(_wrap(ReconcilePage(state: state, client: client)));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('reconcile_empty')), findsNothing);
      expect(find.byKey(const Key('reconcile_needs_me_header')), findsOneWidget);
      expect(find.byKey(const Key('reconcile_retrying_header')), findsOneWidget);
      expect(find.text('需要我处理'), findsOneWidget);
      expect(find.text('系统重试中'), findsWidgets);

      // 无金额 → 「金额待补」+ 原因标签「需要补金额」；有金额 → ¥ 千分位两位小数。
      expect(find.text('便利店'), findsOneWidget);
      expect(find.text('金额待补'), findsOneWidget);
      expect(find.text('需要补金额'), findsOneWidget);
      expect(find.text('待确认入账'), findsNothing);

      expect(find.text('疑似重复：超市'), findsWidgets);
      expect(find.text('疑似重复'), findsOneWidget);
      expect(find.text('¥1,234.50'), findsOneWidget);

      // 服务端重试中条目 + 本机发件箱条目同区。
      expect(find.text('¥6.00'), findsOneWidget);
      expect(find.text('入账重试中'), findsOneWidget);
      expect(find.text('待办「买牛奶」'), findsOneWidget);
      expect(find.text('本机发件箱'), findsOneWidget);
      expect(find.text('系统重试中'), findsNWidgets(2)); // 分区标题 + 发件箱徽标（服务端 payment_retry 显示「入账重试中」）
      expect(find.textContaining('等待同步'), findsWidgets);

      // 响应式：发件箱新增条目后无需重新请求即自动出现在重试区。
      await state.outbox.enqueueUpsert('todos', 't-out-2', <String, dynamic>{
        'title': '交电费',
      });
      await tester.pump();
      expect(find.text('待办「交电费」'), findsOneWidget);
      expect(client.reconcileCalls, 1);

      // 下拉刷新会重新请求并保留本机合并。
      // 测试视口高 2000，RefreshIndicator 触发阈值约为容器高度的 25%（≈486px），
      // 400px 的 fling 不到阈值；直接下拉 800px 后释放即可触发 onRefresh。
      await tester.drag(find.byType(ListView), const Offset(0, 800));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(client.reconcileCalls, 2);
      expect(find.text('待办「交电费」'), findsOneWidget);
    });

    _tallTestWidgets('只有系统重试中条目时不算空态；金额待补不会显示 ¥', (tester) async {
      final client = _FakeClient();
      client.reconcile = () async => <String, dynamic>{
        'date': '2026-12-20',
        'items': <dynamic>[
          <String, dynamic>{
            'key': 'payment_event:9',
            'kind': 'payment_retry',
            'title': '公交',
            'amount': 2,
            'status': 'system_retrying',
          },
        ],
      };
      final state = _FakeState();
      await tester.pumpWidget(_wrap(ReconcilePage(state: state, client: client)));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('reconcile_empty')), findsNothing);
      expect(find.byKey(const Key('reconcile_needs_me_header')), findsNothing);
      expect(find.byKey(const Key('reconcile_retrying_header')), findsOneWidget);
      expect(find.text('系统重试中'), findsOneWidget); // 仅分区标题（服务端项徽标为「入账重试中」）
      expect(find.text('¥2.00'), findsOneWidget);
    });
  });

  // ---------------------------------------------------------------------------
  // FixedCostsPage
  // ---------------------------------------------------------------------------
  group('FixedCostsPage 固定开销', () {
    _tallTestWidgets('默认请求 30 天；加载中 → 空态「未来 30 天没有固定开销」', (tester) async {
      final completer = Completer<Map<String, dynamic>>();
      final client = _FakeClient()..upcoming = (days) => completer.future;
      await tester.pumpWidget(_wrap(FixedCostsPage(client: client)));
      await tester.pump();

      expect(find.text('固定开销'), findsOneWidget);
      expect(find.byKey(const Key('fixed_costs_loading')), findsOneWidget);
      expect(client.requestedDays, <int>[30]);
      expect(find.text('14 天'), findsOneWidget);
      expect(find.text('30 天'), findsOneWidget);
      expect(find.text('60 天'), findsOneWidget);

      completer.complete(<String, dynamic>{
        'from': '2026-12-20',
        'to': '2027-01-19',
        'days': 30,
        'items': <dynamic>[],
        'summary': <String, dynamic>{
          'expected_total': 0,
          'charged_total': 0,
          'overdue_count': 0,
        },
      });
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('fixed_costs_empty')), findsOneWidget);
      expect(find.text('未来 30 天没有固定开销'), findsOneWidget);
      expect(find.byKey(const Key('fixed_costs_summary_expected')), findsOneWidget);
      expect(find.byKey(const Key('fixed_costs_summary_charged')), findsOneWidget);
      expect(find.byKey(const Key('fixed_costs_summary_overdue')), findsOneWidget);
      expect(find.text('¥0.00'), findsNWidgets(2));
      expect(find.text('0 笔'), findsOneWidget);
    });

    _tallTestWidgets('错误态展示重试按钮，点击重试后展示数据', (tester) async {
      var calls = 0;
      final client = _FakeClient();
      final today = _ymd(DateTime.now());
      client.upcoming = (days) async {
        calls++;
        if (calls == 1) {
          throw ApiException(500, '服务开小差了', code: 'internal');
        }
        return <String, dynamic>{
          'days': days,
          'items': <dynamic>[
            <String, dynamic>{
              'key': 'sub:1',
              'kind': 'subscription',
              'title': '视频会员',
              'amount': 25,
              'due_date': today,
              'status': 'expected',
            },
          ],
          'summary': <String, dynamic>{
            'expected_total': 25,
            'charged_total': 0,
            'overdue_count': 0,
          },
        };
      };
      await tester.pumpWidget(_wrap(FixedCostsPage(client: client)));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('fixed_costs_error')), findsOneWidget);
      expect(find.text('固定开销加载失败'), findsOneWidget);
      expect(find.text('服务开小差了'), findsOneWidget);
      expect(find.byKey(const Key('fixed_costs_retry_button')), findsOneWidget);

      await tester.tap(find.byKey(const Key('fixed_costs_retry_button')));
      await tester.pumpAndSettle();
      expect(calls, 2);
      expect(find.byKey(const Key('fixed_costs_error')), findsNothing);
      expect(find.text('视频会员'), findsOneWidget);
      expect(find.text('¥25.00'), findsWidgets);
    });

    _tallTestWidgets('三张汇总卡、到期日分组与友好标签、来源/状态徽标与金额千分位', (tester) async {
      final now = DateTime.now();
      final today = DateTime(now.year, now.month, now.day);
      final tomorrow = _ymd(today.add(const Duration(days: 1)));
      final todayStr = _ymd(today);
      final yesterday = _ymd(today.subtract(const Duration(days: 1)));
      final client = _FakeClient();
      client.upcoming = (days) async => <String, dynamic>{
        'from': todayStr,
        'to': _ymd(today.add(Duration(days: days))),
        'days': days,
        'items': <dynamic>[
          <String, dynamic>{
            'key': 'sub:1',
            'kind': 'subscription',
            'source_id': 's1',
            'title': '视频会员',
            'amount': 25,
            'due_date': todayStr,
            'status': 'expected',
          },
          <String, dynamic>{
            'key': 'rec:2',
            'kind': 'recurring',
            'source_id': 'r1',
            'title': '房租',
            'amount': 3500.5,
            'due_date': tomorrow,
            'status': 'expected',
          },
          <String, dynamic>{
            'key': 'rec:4',
            'kind': 'recurring',
            'source_id': 'r2',
            'title': '水电费',
            'amount': 100.2,
            'due_date': tomorrow,
            'status': 'charged',
          },
          <String, dynamic>{
            'key': 'sub:3',
            'kind': 'subscription',
            'source_id': 's3',
            'title': '云盘会员',
            'amount': 12,
            'due_date': yesterday,
            'status': 'overdue',
          },
        ],
        'summary': <String, dynamic>{
          'expected_total': 3525.5,
          'charged_total': 100.2,
          'overdue_count': 1,
        },
      };
      await tester.pumpWidget(_wrap(FixedCostsPage(client: client)));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('fixed_costs_empty')), findsNothing);
      expect(find.text('预计合计'), findsOneWidget);
      expect(find.text('已扣合计'), findsOneWidget);
      expect(find.text('逾期笔数'), findsOneWidget);
      expect(find.text('¥3,525.50'), findsOneWidget);
      // 已扣合计与水电费条目金额相同（¥100.20 出现两次）。
      expect(find.text('¥100.20'), findsNWidgets(2));
      // 「1 笔」也出现在今天/昨天分组头，这里限定在逾期汇总卡内。
      expect(
        find.descendant(
          of: find.byKey(const Key('fixed_costs_summary_overdue')),
          matching: find.text('1 笔'),
        ),
        findsOneWidget,
      );

      // 金额千分位。
      expect(
        tester.widget<Text>(find.byKey(const Key('fixed_cost_amount_rec:2'))).data,
        '¥3,500.50',
      );
      expect(
        tester.widget<Text>(find.byKey(const Key('fixed_cost_amount_sub:1'))).data,
        '¥25.00',
      );

      // 标题 / 来源标签 / 状态徽标。
      expect(find.text('视频会员'), findsOneWidget);
      expect(find.text('房租'), findsOneWidget);
      expect(find.text('水电费'), findsOneWidget);
      expect(find.text('云盘会员'), findsOneWidget);
      expect(find.text('订阅'), findsNWidgets(2));
      expect(find.text('周期记账'), findsNWidgets(2));
      expect(find.text('预计'), findsNWidgets(2));
      expect(find.text('已扣'), findsOneWidget);
      expect(find.text('逾期待核对'), findsOneWidget);

      // 到期日友好标签：今天 / 明天 / 逾期 1 天。
      // 「<date> · 今天」= 今天分组头（titleSmall）+ 今天到期的预计条目日期行（labelSmall）。
      expect(find.text('$todayStr · 今天'), findsNWidgets(2));
      // 明天分组标题「<date> · 明天」+ 预计状态条目「房租」的日期行（已扣的「水电费」不显示相对日）。
      expect(find.text('$tomorrow · 明天'), findsNWidgets(2));
      expect(find.textContaining('逾期 1 天'), findsWidgets);
      expect(find.textContaining('$yesterday · 逾期 1 天'), findsWidgets);
    });

    _tallTestWidgets('切换 14/30/60 天会按新天数重新请求，并更新空态文案', (tester) async {
      final client = _FakeClient();
      client.upcoming = (days) async => <String, dynamic>{
        'days': days,
        'items': <dynamic>[],
        'summary': <String, dynamic>{
          'expected_total': 0,
          'charged_total': 0,
          'overdue_count': 0,
        },
        'from': '',
        'to': '',
        'requested_at_counter': client.requestedDays.length,
      };
      final state = _FakeState();
      await tester.pumpWidget(
        _wrap(FixedCostsPage(state: state, client: client)),
      );
      await tester.pumpAndSettle();
      expect(client.requestedDays, <int>[30]);
      expect(find.text('未来 30 天没有固定开销'), findsOneWidget);

      await tester.tap(find.text('14 天'));
      await tester.pumpAndSettle();
      expect(client.requestedDays, <int>[30, 14]);
      expect(find.text('未来 14 天没有固定开销'), findsOneWidget);

      await tester.tap(find.text('60 天'));
      await tester.pumpAndSettle();
      expect(client.requestedDays, <int>[30, 14, 60]);
      expect(find.text('未来 60 天没有固定开销'), findsOneWidget);

      // 重复点当前天数不重复请求。
      await tester.tap(find.text('60 天'));
      await tester.pumpAndSettle();
      expect(client.requestedDays, <int>[30, 14, 60]);
    });

    _tallTestWidgets('下拉刷新重新请求固定开销', (tester) async {
      final client = _FakeClient();
      await tester.pumpWidget(_wrap(FixedCostsPage(client: client)));
      await tester.pumpAndSettle();
      expect(client.requestedDays, <int>[30]);

      // 视口高 2000 时 RefreshIndicator 的触发阈值约 486px（容器高度的 25%），
      // 400px 不够；下拉 700px 后释放即可触发 onRefresh。
      await tester.drag(find.byType(ListView), const Offset(0, 700));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(client.requestedDays, <int>[30, 30]);
    });
  });

  // ---------------------------------------------------------------------------
  // r3：ReconcilePage 每项动作（真实接口 / 本机暂存）+ 今日净消费展示
  // ---------------------------------------------------------------------------
  group('ReconcilePage 处理动作与今日净消费（v1.7 r3）', () {
    Map<String, dynamic> payItem({
      required String id,
      required String title,
      String kind = 'payment_pending',
      num? amount,
      String detail = '支付收件箱：待确认入账',
      String occurredAt = '2026-12-20T02:00:00Z',
    }) {
      return <String, dynamic>{
        'key': 'payment_event:$id',
        'kind': kind,
        'title': title,
        'amount': amount,
        'occurred_at': occurredAt,
        'status': 'needs_me',
        'source_id': id,
        'detail': detail,
      };
    }

    Map<String, dynamic> dupItem({
      String id = '2',
      String title = '疑似重复：超市',
      num? amount = 20,
    }) {
      return <String, dynamic>{
        'key': 'transaction:$id',
        'kind': 'duplicate_suspect',
        'title': title,
        'amount': amount,
        'occurred_at': '2026-12-20T02:00:00Z',
        'status': 'needs_me',
        'source_id': id,
        'detail': title,
      };
    }

    _tallTestWidgets('确认入账：调支付事件 resolve（不传金额），成功后刷新并消失', (tester) async {
      final client = _FakeClient();
      var handled = false;
      client.resolvePayment = (id, cents, association) async {
        handled = true;
        return <String, dynamic>{'ok': true};
      };
      client.reconcile = () async => <String, dynamic>{
            'date': '2026-12-20',
            'items': handled
                ? <dynamic>[]
                : <dynamic>[payItem(id: '1', title: '便利店', amount: 18)],
          };
      await tester.pumpWidget(_wrap(ReconcilePage(client: client)));
      await tester.pumpAndSettle();
      expect(find.text('便利店'), findsOneWidget);
      expect(
        find.byKey(const Key('reconcile_act_snooze_payment_event:1')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const Key('reconcile_act_confirm_payment_event:1')),
      );
      await tester.pumpAndSettle();
      // 弹窗确认前不调接口。
      expect(client.resolveCalls, isEmpty);
      expect(find.textContaining('按该笔当前方向记入流水'), findsOneWidget);
      await tester.tap(find.byKey(const Key('reconcile_dialog_confirm')));
      await tester.pumpAndSettle();

      expect(client.resolveCalls.length, 1);
      expect(client.resolveCalls.single['id'], '1');
      expect(client.resolveCalls.single['amountCents'], isNull);
      expect(client.reconcileCalls, 2);
      expect(find.text('便利店'), findsNothing);
      expect(find.byKey(const Key('reconcile_empty')), findsOneWidget);
      expect(find.text('已确认入账'), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
    });

    _tallTestWidgets('补金额并入账：非法金额留在弹窗不调接口，合法金额传 amount_cents', (tester) async {
      final client = _FakeClient();
      var handled = false;
      client.resolvePayment = (id, cents, association) async {
        handled = true;
        return <String, dynamic>{'ok': true};
      };
      client.reconcile = () async => <String, dynamic>{
            'date': '2026-12-20',
            'items': handled
                ? <dynamic>[]
                : <dynamic>[
                    payItem(
                      id: '2',
                      title: '美团外卖',
                      kind: 'needs_amount',
                      detail: '支付收件箱：待补金额后入账',
                    ),
                  ],
          };
      await tester.pumpWidget(_wrap(ReconcilePage(client: client)));
      await tester.pumpAndSettle();
      expect(find.text('美团外卖'), findsOneWidget);
      expect(find.text('金额待补'), findsOneWidget);
      // 缺金额时没有「确认入账」按钮，主按钮是「补金额并入账」。
      expect(
        find.byKey(const Key('reconcile_act_confirm_payment_event:2')),
        findsNothing,
      );

      await tester.tap(
        find.byKey(const Key('reconcile_act_amount_payment_event:2')),
      );
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const Key('reconcile_amount_input')),
        'abc',
      );
      await tester.tap(find.byKey(const Key('reconcile_dialog_confirm')));
      await tester.pumpAndSettle();
      expect(find.text('请输入大于 0 的金额，最多两位小数'), findsOneWidget);
      expect(client.resolveCalls, isEmpty);
      expect(
        find.byKey(const Key('reconcile_amount_input')),
        findsOneWidget,
      );

      await tester.enterText(
        find.byKey(const Key('reconcile_amount_input')),
        '12.34',
      );
      await tester.tap(find.byKey(const Key('reconcile_dialog_confirm')));
      await tester.pumpAndSettle();
      expect(client.resolveCalls.length, 1);
      expect(client.resolveCalls.single['id'], '2');
      expect(client.resolveCalls.single['amountCents'], 1234);
      expect(client.reconcileCalls, 2);
      expect(find.text('美团外卖'), findsNothing);
      expect(find.text('已补金额并入账：¥12.34'), findsOneWidget);
      expect(find.byKey(const Key('reconcile_empty')), findsOneWidget);
    });

    _tallTestWidgets('忽略（不记账）：需二次确认；取消不调接口，确认后调 ignore 并刷新', (tester) async {
      final client = _FakeClient();
      var handled = false;
      client.ignorePayment = (id) async {
        handled = true;
        return <String, dynamic>{'ok': true};
      };
      client.reconcile = () async => <String, dynamic>{
            'date': '2026-12-20',
            'items': handled
                ? <dynamic>[]
                : <dynamic>[payItem(id: '3', title: '奶茶', amount: 5)],
          };
      await tester.pumpWidget(_wrap(ReconcilePage(client: client)));
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const Key('reconcile_act_ignore_payment_event:3')),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('不会记入收支'), findsOneWidget);
      await tester.tap(find.byKey(const Key('reconcile_dialog_cancel')));
      await tester.pumpAndSettle();
      expect(client.ignoreCalls, isEmpty);
      expect(find.text('奶茶'), findsOneWidget);

      await tester.tap(
        find.byKey(const Key('reconcile_act_ignore_payment_event:3')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('reconcile_dialog_confirm')));
      await tester.pumpAndSettle();
      expect(client.ignoreCalls, <String>['3']);
      expect(client.reconcileCalls, 2);
      expect(find.text('奶茶'), findsNothing);
      expect(find.text('已忽略，不记入收支'), findsOneWidget);
    });

    _tallTestWidgets('疑似重复·合并为 1 笔：默认不选，选保留项后调 POST /api/ledger/merges 且绝不发 DELETE，支持撤销恢复', (tester) async {
      final client = _FakeClient();
      final dupWithCandidates = <String, dynamic>{
        ...dupItem(id: '2', title: '小满餐厅', amount: 28),
        'can_merge': true,
        'candidate_ids': <String>['1', '2'],
        'candidates': <Map<String, dynamic>>[
          <String, dynamic>{
            'id': '1',
            'title': '小满餐厅',
            'counterparty': '小满餐厅',
            'source': 'wechat',
            'amount': 28.0,
            'type': 'expense',
            'kind': 'payment',
            'confirm_status': 'confirmed',
            'is_shared': 0,
            'occurred_at': '2026-12-20T04:03:00Z',
            'can_merge': true,
          },
          <String, dynamic>{
            'id': '2',
            'title': '小满餐厅',
            'counterparty': '小满餐厅',
            'source': 'auto_notification',
            'amount': 28.0,
            'type': 'expense',
            'kind': 'payment',
            'confirm_status': 'confirmed',
            'is_shared': 0,
            'occurred_at': '2026-12-20T04:04:00Z',
            'can_merge': true,
          },
        ],
      };
      final items = <Map<String, dynamic>>[
        dupWithCandidates,
        payItem(id: '4', title: '咖啡', amount: 9),
      ];
      client.reconcile = () async => <String, dynamic>{
            'date': '2026-12-20',
            'items': List<Map<String, dynamic>>.from(items),
          };
      client.mergeRows = (keep, remove, _) async {
        items.removeWhere((e) => remove.contains(e['source_id']));
        return <String, dynamic>{'ok': true, 'kept_id': keep, 'removed_ids': remove};
      };
      client.restoreRow = (id) async {
        items.insert(0, dupWithCandidates);
        return <String, dynamic>{'ok': true, 'restored_id': id};
      };
      await tester.pumpWidget(_wrap(ReconcilePage(client: client)));
      await tester.pumpAndSettle();
      expect(find.text('小满餐厅'), findsWidgets);
      expect(
        find.byKey(const Key('reconcile_act_keep_transaction:2')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const Key('reconcile_act_merge_transaction:2')),
      );
      await tester.pumpAndSettle();
      expect(find.text('这两笔是同一次消费吗？'), findsOneWidget);
      // 默认不选保留项，提交按钮禁用。
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const Key('duplicate_merge_confirm_btn')),
            )
            .onPressed,
        isNull,
      );
      // 点击整行选择保留 ID=1。
      await tester.tap(find.byKey(const Key('duplicate_candidate_row_1')));
      await tester.pumpAndSettle();
      expect(find.text('保留此笔'), findsOneWidget);
      expect(find.textContaining('合并后保留 1 笔，计入支出 ¥28.00'), findsOneWidget);

      await tester.tap(find.byKey(const Key('duplicate_merge_confirm_btn')));
      await tester.pumpAndSettle();

      // 绝不发出单笔 DELETE，只走 /api/ledger/merges。
      expect(client.deleteCalls, isEmpty);
      expect(client.mergeCalls, hasLength(1));
      expect(client.mergeCalls.single['keep'], '1');
      expect(client.mergeCalls.single['remove'], <String>['2']);
      expect(find.byKey(const Key('duplicate_merge_outcome_card')), findsOneWidget);
      expect(find.textContaining('已合并，保留 小满餐厅 ¥28.00'), findsWidgets);

      // 撤销合并应调用 restoreLedgerRow，且绝不发 DELETE。
      await tester.tap(find.byKey(const Key('duplicate_merge_outcome_undo_btn')));
      await tester.pumpAndSettle();
      expect(client.restoreCalls, <String>['2']);
      expect(client.deleteCalls, isEmpty);
      expect(find.byKey(const Key('duplicate_merge_outcome_card')), findsNothing);
    });

    _tallTestWidgets('疑似重复·旧服务缺少候选时禁用合并且绝不回退 DELETE', (tester) async {
      final client = _FakeClient();
      client.reconcile = () async => <String, dynamic>{
            'date': '2026-12-20',
            'items': <dynamic>[dupItem(id: '2', title: '疑似重复：超市', amount: 20)],
          };
      await tester.pumpWidget(_wrap(ReconcilePage(client: client)));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const Key('reconcile_dup_missing_candidates_transaction:2')),
        findsOneWidget,
      );
      await tester.tap(
        find.byKey(const Key('reconcile_act_merge_transaction:2')),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('duplicate_merge_blocked_banner')), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const Key('duplicate_merge_confirm_btn')),
            )
            .onPressed,
        isNull,
      );
      expect(client.deleteCalls, isEmpty);
      expect(client.mergeCalls, isEmpty);
    });

    _tallTestWidgets('保留两笔 / 稍后处理只在本机暂存：不调写接口，可全部恢复；全部暂存后显示空态', (tester) async {
      final client = _FakeClient();
      client.reconcile = () async => <String, dynamic>{
            'date': '2026-12-20',
            'items': <dynamic>[
              dupItem(id: '5', title: '疑似重复：打车', amount: 30),
              payItem(id: '6', title: '咖啡', amount: 9),
            ],
          };
      await tester.pumpWidget(_wrap(ReconcilePage(client: client)));
      await tester.pumpAndSettle();

      // 保留两笔：本机标记，不调任何写接口。
      await tester.tap(
        find.byKey(const Key('reconcile_act_keep_transaction:5')),
      );
      await tester.pumpAndSettle();
      expect(client.resolveCalls, isEmpty);
      expect(client.ignoreCalls, isEmpty);
      expect(client.deleteCalls, isEmpty);
      expect(client.confirmCalls, isEmpty);
      expect(client.reconcileCalls, 1);
      expect(find.text('疑似重复：打车'), findsNothing);
      expect(find.textContaining('已在本机标记保留两笔'), findsOneWidget);
      expect(find.textContaining('已稍后处理 1 项'), findsOneWidget);

      // 稍后处理支付事件 → 两组都空 → 空态；恢复后条目回来。
      await tester.tap(
        find.byKey(const Key('reconcile_act_snooze_payment_event:6')),
      );
      await tester.pumpAndSettle();
      expect(find.text('咖啡'), findsNothing);
      expect(find.byKey(const Key('reconcile_empty')), findsOneWidget);
      expect(find.textContaining('已稍后处理 2 项'), findsOneWidget);

      await tester.tap(find.byKey(const Key('reconcile_restore_snoozed')));
      await tester.pumpAndSettle();
      expect(find.text('疑似重复：打车'), findsOneWidget);
      expect(find.text('咖啡'), findsOneWidget);
      expect(find.byKey(const Key('reconcile_empty')), findsNothing);
      expect(find.text('已恢复稍后处理的条目'), findsOneWidget);
    });

    _tallTestWidgets('动作失败：version_conflict 提示并自动刷新；按钮恢复可点，重试成功后消失', (tester) async {
      final client = _FakeClient();
      var resolved = false;
      var attempts = 0;
      client.resolvePayment = (id, cents, association) async {
        attempts++;
        if (attempts == 1) {
          throw ApiException(409, 'version conflict', code: 'version_conflict');
        }
        resolved = true;
        return <String, dynamic>{'ok': true};
      };
      client.reconcile = () async => <String, dynamic>{
            'date': '2026-12-20',
            'items': resolved
                ? <dynamic>[]
                : <dynamic>[payItem(id: '7', title: '打车', amount: 30)],
          };
      await tester.pumpWidget(_wrap(ReconcilePage(client: client)));
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const Key('reconcile_act_confirm_payment_event:7')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('reconcile_dialog_confirm')));
      await tester.pumpAndSettle();
      expect(client.resolveCalls.length, 1);
      expect(client.reconcileCalls, 2); // 409 后自动刷新
      expect(find.text('该条目已被更新，已为你刷新，请重试'), findsOneWidget);
      // 条目仍在（服务端仍返回），按钮恢复可点。
      expect(find.text('打车'), findsOneWidget);
      final btn = tester.widget<FilledButton>(
        find.byKey(const Key('reconcile_act_confirm_payment_event:7')),
      );
      expect(btn.onPressed, isNotNull);

      await tester.tap(
        find.byKey(const Key('reconcile_act_confirm_payment_event:7')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('reconcile_dialog_confirm')));
      await tester.pumpAndSettle();
      expect(client.resolveCalls.length, 2);
      expect(client.reconcileCalls, 3);
      expect(find.text('打车'), findsNothing);
      expect(find.text('已确认入账'), findsOneWidget);
    });

    _tallTestWidgets('动作失败：403 显示无权限提示且不刷新列表', (tester) async {
      final client = _FakeClient();
      client.ignorePayment = (id) async =>
          throw ApiException(403, '只有记录人可以忽略', code: 'forbidden');
      client.reconcile = () async => <String, dynamic>{
            'date': '2026-12-20',
            'items': <dynamic>[payItem(id: '8', title: '电影票', amount: 45)],
          };
      await tester.pumpWidget(_wrap(ReconcilePage(client: client)));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('reconcile_act_ignore_payment_event:8')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('reconcile_dialog_confirm')));
      await tester.pumpAndSettle();
      expect(client.ignoreCalls, <String>['8']);
      expect(client.reconcileCalls, 1);
      expect(find.text('没有权限处理该条目（仅记录人可确认或删除）'), findsOneWidget);
      expect(find.text('电影票'), findsOneWidget);
      expect(
        tester
            .widget<TextButton>(
              find.byKey(const Key('reconcile_act_snooze_payment_event:8')),
            )
            .onPressed,
        isNotNull,
      );
    });

    _tallTestWidgets('待确认账单·确认入账：调 PUT /api/transactions 确认并刷新', (tester) async {
      final client = _FakeClient();
      var ok = false;
      client.confirmTxn = (id) async {
        ok = true;
        return <String, dynamic>{
          'row': <String, dynamic>{'id': id, 'confirm_status': 'confirmed'},
        };
      };
      client.reconcile = () async => <String, dynamic>{
            'date': '2026-12-20',
            'items': ok
                ? <dynamic>[]
                : <dynamic>[
                    <String, dynamic>{
                      'key': 'transaction:9',
                      'kind': 'bill_pending',
                      'title': '自动记账：超市',
                      'amount': 66.5,
                      'occurred_at': '2026-12-20T02:00:00Z',
                      'status': 'needs_me',
                      'source_id': '9',
                      'detail': '自动记账生成的待确认账单',
                    },
                  ],
          };
      await tester.pumpWidget(_wrap(ReconcilePage(client: client)));
      await tester.pumpAndSettle();
      expect(find.text('自动记账：超市'), findsOneWidget);
      expect(
        find.byKey(const Key('reconcile_act_keep_transaction:9')),
        findsNothing,
      );
      expect(
        find.byKey(const Key('reconcile_act_confirm_transaction:9')),
        findsOneWidget,
      );

      await tester.tap(
        find.byKey(const Key('reconcile_act_confirm_transaction:9')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('reconcile_dialog_confirm')));
      await tester.pumpAndSettle();
      expect(client.confirmCalls, <String>['9']);
      expect(client.reconcileCalls, 2);
      expect(find.text('自动记账：超市'), findsNothing);
      expect(find.text('已确认入账'), findsOneWidget);
    });

    _tallTestWidgets('今日净消费：消费 300 − 退款 50 = 250，还信用卡 300 列示但不计入净消费', (tester) async {
      final client = _FakeClient();
      final state = _FakeState(
        transactions: <Map<String, dynamic>>[
          <String, dynamic>{
            'amount': 300,
            'type': 'expense',
            'kind': 'payment',
            'occurred_at': '2026-12-20T02:00:00Z',
            'confirm_status': 'confirmed',
          },
          <String, dynamic>{
            'amount': 50,
            'type': 'income',
            'kind': 'refund',
            'occurred_at': '2026-12-20T03:00:00Z',
            'confirm_status': 'confirmed',
          },
          <String, dynamic>{
            'amount': 300,
            'type': 'expense',
            'kind': 'transfer',
            'occurred_at': '2026-12-20T04:00:00Z',
            'confirm_status': 'confirmed',
          },
          <String, dynamic>{
            'amount': 5000,
            'type': 'income',
            'category': '工资',
            'occurred_at': '2026-12-20T05:00:00Z',
            'confirm_status': 'confirmed',
          },
          <String, dynamic>{
            'amount': 99,
            'type': 'expense',
            'kind': 'payment',
            'occurred_at': '2026-12-20T06:00:00Z',
            'confirm_status': 'pending',
          },
          <String, dynamic>{
            'amount': 66,
            'type': 'expense',
            'kind': 'payment',
            'occurred_at': '2026-12-19T06:00:00Z',
            'confirm_status': 'confirmed',
          },
        ],
      );
      client.reconcile = () async => <String, dynamic>{
            'date': '2026-12-20',
            'items': <dynamic>[],
            'needs_me_count': 0,
          };
      await tester.pumpWidget(
        _wrap(ReconcilePage(client: client, state: state)),
      );
      await tester.pumpAndSettle();
      final net = tester.widget<Text>(
        find.byKey(const Key('reconcile_net_amount')),
      );
      expect(net.data, '¥250.00');
      expect(find.text('今日净消费'), findsOneWidget);
      expect(find.textContaining('今日支出 ¥300.00'), findsOneWidget);
      expect(find.textContaining('退款 ¥50.00'), findsOneWidget);
      expect(find.textContaining('还信用卡/内部划转（¥300.00）'), findsOneWidget);
      expect(find.textContaining('普通收入、红包不计入净消费'), findsOneWidget);
      // 净消费卡片在空态下也展示。
      expect(find.byKey(const Key('reconcile_empty')), findsOneWidget);
    });
  });

  // ---------------------------------------------------------------------------
  // r3：FixedCostsPage 调整动作（跳过一次 / 改当次金额 / 恢复默认）与重复提示
  // ---------------------------------------------------------------------------
  group('FixedCostsPage 调整动作（v1.7 r3）', () {
    _tallTestWidgets('跳过一次：取消不调接口；确认后调 adjustments（skip + 幂等键）→ 刷新为已跳过且不计入逾期', (tester) async {
      final client = _FakeClient();
      final today = _ymd(DateTime.now());
      final key = 'recurring:r1:$today';
      var version = 0;
      var skipped = false;
      client.upcoming = (days) async => <String, dynamic>{
            'days': days,
            'today': today,
            'items': <dynamic>[
              <String, dynamic>{
                'key': key,
                'kind': 'recurring',
                'source_id': 'r1',
                'title': '房租',
                'amount': 3200,
                'base_amount': 3200,
                'due_date': today,
                'status': skipped ? 'skipped' : 'overdue',
                'skipped': skipped,
                'adjustment_version': version,
                'possible_duplicate': false,
                'possible_duplicates': <String>[],
              },
            ],
            'summary': <String, dynamic>{
              'expected_total': 0,
              'charged_total': 0,
              'overdue_count': skipped ? 0 : 1,
              'expected_count': skipped ? 0 : 1,
              'skipped_count': skipped ? 1 : 0,
              'skipped_total': skipped ? 3200 : 0,
            },
            'duplicate_groups': <dynamic>[],
          };
      client.adjust = (args) async {
        if (args['expectedVersion'] != version) {
          throw ApiException(409, 'version conflict', code: 'version_conflict');
        }
        if (args['action'] == 'skip') {
          skipped = true;
        } else if (args['action'] == 'restore') {
          skipped = false;
        }
        version++;
        return <String, dynamic>{
          'adjustment': <String, dynamic>{
            'key': key,
            'version': version,
            'skipped': skipped,
          },
          'replayed': false,
        };
      };
      await tester.pumpWidget(_wrap(FixedCostsPage(client: client)));
      await tester.pumpAndSettle();
      expect(find.text('房租'), findsOneWidget);
      expect(find.text('逾期待核对'), findsOneWidget);
      expect(find.text('已跳过本次'), findsNothing);
      expect(find.byKey(Key('fixed_cost_act_restore_$key')), findsNothing);

      // 取消不调接口。
      await tester.tap(find.byKey(Key('fixed_cost_act_skip_$key')));
      await tester.pumpAndSettle();
      expect(find.textContaining('不会生成或修改真实交易'), findsOneWidget);
      expect(client.adjustCalls, isEmpty);
      await tester.tap(find.byKey(const Key('fixed_cost_dialog_cancel')));
      await tester.pumpAndSettle();
      expect(client.adjustCalls, isEmpty);
      expect(find.text('逾期待核对'), findsOneWidget);

      // 确认跳过。
      await tester.tap(find.byKey(Key('fixed_cost_act_skip_$key')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('fixed_cost_dialog_confirm')));
      await tester.pumpAndSettle();
      expect(client.adjustCalls.length, 1);
      expect(client.adjustCalls.single['key'], key);
      expect(client.adjustCalls.single['action'], 'skip');
      expect(client.adjustCalls.single['amount'], isNull);
      expect(client.adjustCalls.single['expectedVersion'], 0);
      final idem = client.adjustCalls.single['idempotencyKey'] as String?;
      expect(idem, isNotNull);
      expect(idem!.isNotEmpty, isTrue);
      expect(client.requestedDays, <int>[30, 30]);
      expect(find.text('已跳过本次'), findsOneWidget);
      expect(find.text('逾期待核对'), findsNothing);
      expect(find.byKey(Key('fixed_cost_skipped_$key')), findsOneWidget);
      expect(find.byKey(const Key('fixed_costs_skipped_note')), findsOneWidget);
      expect(find.textContaining('已跳过 1 笔（合计 ¥3,200.00）'), findsOneWidget);
      expect(find.text('已跳过本期「房租」，下期照常'), findsOneWidget);
      expect(find.byKey(Key('fixed_cost_act_skip_$key')), findsNothing);
      expect(find.byKey(Key('fixed_cost_act_restore_$key')), findsOneWidget);
      // 汇总卡：逾期 0 笔。
      expect(find.text('0 笔'), findsOneWidget);

      // 恢复默认：携带最新 adjustment_version=1。
      await tester.tap(find.byKey(Key('fixed_cost_act_restore_$key')));
      await tester.pumpAndSettle();
      expect(find.textContaining('将恢复按规则默认金额 ¥3,200.00 预计扣款'), findsOneWidget);
      await tester.tap(find.byKey(const Key('fixed_cost_dialog_confirm')));
      await tester.pumpAndSettle();
      expect(client.adjustCalls.length, 2);
      expect(client.adjustCalls[1]['action'], 'restore');
      expect(client.adjustCalls[1]['expectedVersion'], 1);
      expect(client.adjustCalls[1]['amount'], isNull);
      expect(client.requestedDays, <int>[30, 30, 30]);
      expect(find.text('逾期待核对'), findsOneWidget);
      expect(find.text('已恢复默认金额：房租'), findsOneWidget);
      expect(find.byKey(const Key('fixed_costs_skipped_note')), findsNothing);
    });

    _tallTestWidgets('改当次金额：非法输入留在弹窗；合法金额只改本期（set_amount）并显示已调整与恢复默认', (tester) async {
      final client = _FakeClient();
      final today = _ymd(DateTime.now());
      final key = 'subscription:s1:$today';
      var version = 0;
      var amount = 25.0;
      client.upcoming = (days) async => <String, dynamic>{
            'days': days,
            'today': today,
            'items': <dynamic>[
              <String, dynamic>{
                'key': key,
                'kind': 'subscription',
                'source_id': 's1',
                'title': '视频会员',
                'amount': amount,
                'base_amount': 25.0,
                'due_date': today,
                'status': 'expected',
                'skipped': false,
                'adjustment_version': version,
                'possible_duplicate': false,
                'possible_duplicates': <String>[],
              },
            ],
            'summary': <String, dynamic>{
              'expected_total': amount,
              'charged_total': 0,
              'overdue_count': 0,
              'expected_count': 1,
              'skipped_count': 0,
              'skipped_total': 0,
            },
            'duplicate_groups': <dynamic>[],
          };
      client.adjust = (args) async {
        final action = args['action'] as String;
        if (action == 'set_amount') {
          amount = (args['amount'] as num).toDouble();
        } else if (action == 'restore') {
          amount = 25.0;
        }
        version = (args['expectedVersion'] as int) + 1;
        return <String, dynamic>{
          'adjustment': <String, dynamic>{
            'key': key,
            'version': version,
            'effective_amount': amount,
          },
          'replayed': false,
        };
      };
      await tester.pumpWidget(_wrap(FixedCostsPage(client: client)));
      await tester.pumpAndSettle();
      expect(find.byKey(Key('fixed_cost_adjusted_$key')), findsNothing);
      expect(find.byKey(Key('fixed_cost_act_restore_$key')), findsNothing);

      await tester.tap(find.byKey(Key('fixed_cost_act_amount_$key')));
      await tester.pumpAndSettle();
      // 预填当前金额。
      expect(
        tester
            .widget<TextField>(
              find.byKey(const Key('fixed_cost_amount_input')),
            )
            .controller!
            .text,
        '25.00',
      );
      await tester.enterText(
        find.byKey(const Key('fixed_cost_amount_input')),
        '0',
      );
      await tester.tap(find.byKey(const Key('fixed_cost_dialog_confirm')));
      await tester.pumpAndSettle();
      expect(
        find.text('请输入大于 0 的金额，最多两位小数（上限 9,999,999.99）'),
        findsOneWidget,
      );
      expect(client.adjustCalls, isEmpty);
      await tester.enterText(
        find.byKey(const Key('fixed_cost_amount_input')),
        '1.234',
      );
      await tester.tap(find.byKey(const Key('fixed_cost_dialog_confirm')));
      await tester.pumpAndSettle();
      expect(client.adjustCalls, isEmpty);
      expect(
        find.byKey(const Key('fixed_cost_amount_input')),
        findsOneWidget,
      );

      await tester.enterText(
        find.byKey(const Key('fixed_cost_amount_input')),
        '29.9',
      );
      await tester.tap(find.byKey(const Key('fixed_cost_dialog_confirm')));
      await tester.pumpAndSettle();
      expect(client.adjustCalls.length, 1);
      expect(client.adjustCalls.single['key'], key);
      expect(client.adjustCalls.single['action'], 'set_amount');
      expect(client.adjustCalls.single['amount'], 29.9);
      expect(client.adjustCalls.single['expectedVersion'], 0);
      expect(
        (client.adjustCalls.single['idempotencyKey'] as String).isNotEmpty,
        isTrue,
      );
      expect(client.requestedDays, <int>[30, 30]);
      expect(find.text('已将本期金额改为 ¥29.90（仅本次生效）'), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(Key('fixed_cost_amount_$key'))).data,
        '¥29.90',
      );
      expect(
        tester.widget<Text>(find.byKey(Key('fixed_cost_adjusted_$key'))).data,
        contains('规则默认 ¥25.00'),
      );
      expect(find.byKey(Key('fixed_cost_act_restore_$key')), findsOneWidget);

      // 规则默认金额未被修改：恢复后回到 25.00。
      await tester.tap(find.byKey(Key('fixed_cost_act_restore_$key')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('fixed_cost_dialog_confirm')));
      await tester.pumpAndSettle();
      expect(client.adjustCalls.length, 2);
      expect(client.adjustCalls[1]['action'], 'restore');
      expect(client.adjustCalls[1]['expectedVersion'], 1);
      expect(
        tester.widget<Text>(find.byKey(Key('fixed_cost_amount_$key'))).data,
        '¥25.00',
      );
      expect(find.byKey(Key('fixed_cost_adjusted_$key')), findsNothing);
      expect(find.text('已恢复默认金额：视频会员'), findsOneWidget);
    });

    _tallTestWidgets('version_conflict 409：提示已被他人更新并刷新，随后用最新版本重试成功', (tester) async {
      final client = _FakeClient();
      final today = _ymd(DateTime.now());
      final key = 'recurring:r2:$today';
      var version = 0;
      var skipped = false;
      client.upcoming = (days) async => <String, dynamic>{
            'days': days,
            'items': <dynamic>[
              <String, dynamic>{
                'key': key,
                'kind': 'recurring',
                'title': '宽带',
                'amount': 60,
                'base_amount': 60,
                'due_date': today,
                'status': skipped ? 'skipped' : 'expected',
                'skipped': skipped,
                'adjustment_version': version,
              },
            ],
            'summary': <String, dynamic>{
              'expected_total': skipped ? 0 : 60,
              'charged_total': 0,
              'overdue_count': 0,
              'skipped_count': skipped ? 1 : 0,
              'skipped_total': skipped ? 60 : 0,
            },
          };
      client.adjust = (args) async {
        if (args['expectedVersion'] == 0) {
          // 模拟他人刚刚调整过：服务端版本已变为 1。
          version = 1;
          throw ApiException(409, 'version conflict', code: 'version_conflict');
        }
        skipped = true;
        version = (args['expectedVersion'] as int) + 1;
        return <String, dynamic>{
          'adjustment': <String, dynamic>{'key': key, 'version': version},
          'replayed': false,
        };
      };
      await tester.pumpWidget(_wrap(FixedCostsPage(client: client)));
      await tester.pumpAndSettle();
      expect(find.text('宽带'), findsOneWidget);
      expect(find.text('预计'), findsOneWidget);

      await tester.tap(find.byKey(Key('fixed_cost_act_skip_$key')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('fixed_cost_dialog_confirm')));
      await tester.pumpAndSettle();
      expect(client.adjustCalls.length, 1);
      expect(client.adjustCalls.single['expectedVersion'], 0);
      expect(client.requestedDays, <int>[30, 30]);
      expect(find.text('该笔开销已被他人更新，已为你刷新，请重试'), findsOneWidget);
      expect(find.text('宽带'), findsOneWidget);
      expect(find.text('预计'), findsOneWidget);

      await tester.tap(find.byKey(Key('fixed_cost_act_skip_$key')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('fixed_cost_dialog_confirm')));
      await tester.pumpAndSettle();
      expect(client.adjustCalls.length, 2);
      expect(client.adjustCalls[1]['expectedVersion'], 1);
      expect(client.requestedDays, <int>[30, 30, 30]);
      expect(find.text('已跳过本次'), findsOneWidget);
      expect(find.text('已跳过本期「宽带」，下期照常'), findsOneWidget);
    });

    _tallTestWidgets('无权调整周期记账（403）：提示仅规则归属人可调整且不自动刷新', (tester) async {
      final client = _FakeClient();
      final today = _ymd(DateTime.now());
      final key = 'recurring:r3:$today';
      client.upcoming = (days) async => <String, dynamic>{
            'days': days,
            'items': <dynamic>[
              <String, dynamic>{
                'key': key,
                'kind': 'recurring',
                'title': '物业费',
                'amount': 180,
                'base_amount': 180,
                'due_date': today,
                'status': 'expected',
                'skipped': false,
                'adjustment_version': 0,
              },
            ],
            'summary': <String, dynamic>{
              'expected_total': 180,
              'charged_total': 0,
              'overdue_count': 0,
            },
          };
      client.adjust = (args) async =>
          throw ApiException(403, '只有规则归属人可以调整', code: 'forbidden');
      await tester.pumpWidget(_wrap(FixedCostsPage(client: client)));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(Key('fixed_cost_act_skip_$key')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('fixed_cost_dialog_confirm')));
      await tester.pumpAndSettle();
      expect(client.adjustCalls.length, 1);
      expect(client.requestedDays, <int>[30]);
      expect(find.text('没有权限调整该周期记账（仅规则归属人可调整）'), findsOneWidget);
      expect(find.text('预计'), findsOneWidget);
    });

    _tallTestWidgets('重复扣款仅提示不合并；已跳过项不显示为逾期/已扣且不再提供「跳过一次」', (tester) async {
      final client = _FakeClient();
      final today = _ymd(DateTime.now());
      final keyA = 'recurring:a:$today';
      final keyB = 'recurring:b:$today';
      final keyC = 'subscription:c:$today';
      client.upcoming = (days) async => <String, dynamic>{
            'days': days,
            'today': today,
            'items': <dynamic>[
              <String, dynamic>{
                'key': keyA,
                'kind': 'recurring',
                'title': '宽带续费',
                'amount': 60,
                'base_amount': 60,
                'due_date': today,
                'status': 'skipped',
                'skipped': true,
                'adjustment_version': 1,
                'possible_duplicate': true,
                'possible_duplicates': <String>[keyB],
              },
              <String, dynamic>{
                'key': keyB,
                'kind': 'recurring',
                'title': '宽带费',
                'amount': 60,
                'base_amount': 60,
                'due_date': today,
                'status': 'overdue',
                'skipped': false,
                'adjustment_version': 0,
                'possible_duplicate': true,
                'possible_duplicates': <String>[keyA],
              },
              <String, dynamic>{
                'key': keyC,
                'kind': 'subscription',
                'title': '水电费',
                'amount': 88,
                'base_amount': 88,
                'due_date': today,
                'status': 'charged',
                'skipped': false,
                'adjustment_version': 0,
              },
            ],
            'summary': <String, dynamic>{
              'expected_total': 0,
              'charged_total': 88,
              'overdue_count': 1,
              'skipped_count': 1,
              'skipped_total': 60,
            },
            'duplicate_groups': <dynamic>[
              <String, dynamic>{
                'due_date': today,
                'reason': 'similar_title',
                'keys': <String>[keyA, keyB],
                'message': '「宽带续费」与「宽带费」同日到期且金额相同，请确认是否为同一笔扣款',
              },
            ],
          };
      await tester.pumpWidget(_wrap(FixedCostsPage(client: client)));
      await tester.pumpAndSettle();
      // 顶部非阻断提示。
      expect(find.byKey(const Key('fixed_costs_duplicate_hint')), findsOneWidget);
      expect(find.textContaining('仅提示，不会自动合并'), findsWidgets);
      expect(
        find.text('「宽带续费」与「宽带费」同日到期且金额相同，请确认是否为同一笔扣款'),
        findsOneWidget,
      );
      expect(find.textContaining('预测不会自动生成真实交易'), findsOneWidget);
      // 跳过摘要。
      expect(find.byKey(const Key('fixed_costs_skipped_note')), findsOneWidget);
      expect(find.textContaining('已跳过 1 笔（合计 ¥60.00）'), findsOneWidget);
      // 已跳过项：徽标「已跳过本次」、无「跳过一次」，但可改金额/恢复默认。
      expect(find.text('已跳过本次'), findsOneWidget);
      expect(find.byKey(Key('fixed_cost_skipped_$keyA')), findsOneWidget);
      expect(find.byKey(Key('fixed_cost_act_skip_$keyA')), findsNothing);
      expect(find.byKey(Key('fixed_cost_act_amount_$keyA')), findsOneWidget);
      expect(find.byKey(Key('fixed_cost_act_restore_$keyA')), findsOneWidget);
      // 已跳过的不再提示重复。
      expect(find.byKey(Key('fixed_cost_dup_$keyA')), findsNothing);
      // 仍逾期的 B：徽标「逾期待核对」+ 重复提示；可跳过一次。
      expect(find.text('逾期待核对'), findsOneWidget);
      expect(find.byKey(Key('fixed_cost_dup_$keyB')), findsOneWidget);
      expect(find.byKey(Key('fixed_cost_act_skip_$keyB')), findsOneWidget);
      // 已扣项：只展示，没有调整按钮。
      expect(find.text('已扣'), findsWidgets);
      expect(find.byKey(Key('fixed_cost_act_skip_$keyC')), findsNothing);
      expect(find.byKey(Key('fixed_cost_act_amount_$keyC')), findsNothing);
      expect(find.byKey(Key('fixed_cost_act_restore_$keyC')), findsNothing);
      // 汇总：逾期 1 笔；被跳过的 ¥60.00 仍展示为「已跳过本次」。
      expect(find.text('1 笔'), findsOneWidget);
    });
  });
}
