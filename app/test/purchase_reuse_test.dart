// F4「照上次买」测试：
//  A. 纯逻辑：数量保守解析、分类、草稿规则（partial/remaining/bought/substitute/extra）、
//     单位不同不合并、规格保留、差异对比、本机关闭偏好；
//  B. PurchaseReuseRepository：最近记录读取与替代品实际购得读取（fake API 客户端，不走网络）；
//  C. 真实 AppState + Outbox 写入路径：只写勾选项/不复制认领金额凭证、保留原认领、
//     失败回滚保留草稿可重试、离线失败不产生幽灵写、并发/重复提交幂等、中途清单变化阻断；
//  D. Widget：家庭购物页入口（无记录/失败/隐藏/恢复）、sheet 交互（partial/替代/extra/
//     取消零写入/失败重试/连点防重/中途变化重新预览）、窄屏可用。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/features/purchase_flow/purchase_flow_models.dart';
import 'package:lifeos_app/features/purchase_flow/purchase_reuse.dart';
import 'package:lifeos_app/features/purchase_flow/purchase_reuse_entry_prefs.dart';
import 'package:lifeos_app/features/purchase_flow/purchase_reuse_repository.dart';
import 'package:lifeos_app/features/purchase_flow/purchase_reuse_sheet.dart';
import 'package:lifeos_app/pages/family_hub_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/services/shopping_reuse_write.dart';
import 'package:shared_preferences/shared_preferences.dart';

// ---------------------------------------------------------------------------
// 测试夹具与 fake
// ---------------------------------------------------------------------------

/// 构造采购行原始 JSON；默认 kind=planned / status=planned，与服务端视图一致。
Map<String, dynamic> _ij(
  String id,
  String title, {
  String kind = 'planned',
  String status = 'planned',
  String? qtyText,
  String? unit,
  String? shoppingItemId,
  num planned = 0,
  num purchased = 0,
  num substitute = 0,
  num remaining = 0,
  bool claimReleased = false,
  String? claimedBy,
}) =>
    <String, dynamic>{
      'id': id,
      'kind': kind,
      'status': status,
      'title': title,
      'qty_text': qtyText,
      'unit': unit,
      'shopping_item_id': shoppingItemId,
      'planned_qty': planned,
      'purchased_qty': purchased,
      'substitute_qty': substitute,
      'remaining_qty': remaining,
      'claim_released': claimReleased,
      'claimed_by': claimedBy,
    };

RunItem _it(String id, String title, {String kind = 'planned', String status = 'planned'}) =>
    RunItem.fromJson(_ij(id, title, kind: kind, status: status));

ShoppingRun _run(
  List<Map<String, dynamic>> items, {
  String id = 'run-1',
  String title = '周末采购',
  String? receiptId,
  String status = 'matched',
}) =>
    ShoppingRun.fromJson(<String, dynamic>{
      'run_id': id,
      'title': title,
      'status': status,
      'version': 1,
      'receipt_id': ?receiptId,
      'items': items,
    });

/// 家庭购物清单本地行（shopping 表只有 id/title/qty/claimed_by/added_by/is_done 等）。
Map<String, dynamic> _row(
  String id,
  String title,
  String qty, {
  String? claimedBy,
  int isDone = 0,
  Map<String, dynamic> extra = const <String, dynamic>{},
}) =>
    <String, dynamic>{
      'id': id,
      'title': title,
      'qty': qty,
      'is_done': isDone,
      'added_by': '家人',
      'claimed_by': ?claimedBy,
      ...extra,
    };

ReuseDraft _draftOf(
  ShoppingRun run,
  List<Map<String, dynamic>> rows, {
  Map<String, SubstituteActual> actuals = const <String, SubstituteActual>{},
  String prefix = 'new',
}) {
  var n = 0;
  return ReuseDraft.fromRun(
    run,
    rows,
    substituteActuals: actuals,
    idGenerator: () => '$prefix-${++n}',
  );
}

/// fake API 客户端：覆盖 AppState.client，所有写入只落内存并记录 payload。
class _ReuseApi extends LifeOsApiClient {
  _ReuseApi() : super(baseUrl: 'http://127.0.0.1:9', apiKey: 'test-key');

  final Map<String, Map<String, Map<String, dynamic>>> store = {};
  final List<(String, Map<String, dynamic>)> upserts = [];
  final List<String> requested = [];
  final Map<String, Map<String, dynamic>> jsonByPath = {};
  final Set<String> failingPaths = {};

  /// 非空时 upsertResource 会等待它完成（模拟慢网络/在途请求）。
  Future<void>? hold;

  Future<Map<String, dynamic>> Function(String resource, Map<String, dynamic> row)?
      onUpsert;

  @override
  Future<Map<String, dynamic>> requestJson(
    String method,
    String path, {
    Map<String, dynamic>? body,
  }) async {
    requested.add('$method $path');
    if (failingPaths.contains(path)) {
      throw ApiException(500, 'boom');
    }
    final hit = jsonByPath[path];
    if (hit != null) return Map<String, dynamic>.from(hit);
    throw ApiException(404, 'not found: $method $path');
  }

  @override
  Future<Map<String, dynamic>> upsertResource(
    String resource,
    Map<String, dynamic> row,
  ) async {
    upserts.add((resource, Map<String, dynamic>.from(row)));
    final gate = hold;
    if (gate != null) await gate;
    final handler = onUpsert;
    if (handler != null) return handler(resource, row);
    return _merge(resource, row);
  }

  Map<String, dynamic> _merge(String resource, Map<String, dynamic> row) {
    final id = '${row['id']}';
    final stored = <String, dynamic>{
      ...(store[resource]?[id] ?? const <String, dynamic>{}),
      ...row,
      'id': id,
    };
    (store[resource] ??= <String, Map<String, dynamic>>{})[id] = stored;
    return <String, dynamic>{'ok': true, 'row': stored};
  }

  /// 供 onUpsert 回调里模拟成功合并。
  Map<String, dynamic> mergeOk(String resource, Map<String, dynamic> row) =>
      _merge(resource, row);

  @override
  Future<List<Map<String, dynamic>>> listResource(
    String resource, {
    int pageSize = 2000,
    String? cursor,
  }) async =>
      <Map<String, dynamic>>[
        for (final r in (store[resource] ?? const <String, Map<String, dynamic>>{}).values)
          Map<String, dynamic>.from(r),
      ];
}

/// 真实 AppState 子类：注入 fake client，禁用同步副作用。
class _TestState extends AppState {
  _TestState(this.api, {bool online = true}) {
    serverUrl = 'http://127.0.0.1:9';
    apiKey = online ? 'test-key' : '';
    currentMember = <String, dynamic>{'id': 'me', 'name': '我', 'role': 'member'};
  }

  final _ReuseApi api;

  @override
  LifeOsApiClient get client => api;

  @override
  Future<void> syncResource(String resource) async {}

  @override
  Future<void> syncAll() async {}
}

/// 家庭购物页的假仓库（不触网）。
class _FakeReuseRepository extends PurchaseReuseRepository {
  _FakeReuseRepository(
    super.state, {
    this.run,
    Map<String, SubstituteActual>? actuals,
    this.error,
  }) : actuals = actuals ?? const <String, SubstituteActual>{};

  ShoppingRun? run;
  Map<String, SubstituteActual> actuals;
  Object? error;
  int fetchCount = 0;
  int actualsCount = 0;

  @override
  Future<ShoppingRun?> fetchRecent() async {
    fetchCount++;
    final e = error;
    if (e != null) throw e;
    return run;
  }

  @override
  Future<Map<String, SubstituteActual>> fetchSubstituteActuals(
    ShoppingRun run,
  ) async {
    actualsCount++;
    return actuals;
  }
}

Future<void> _waitFor(bool Function() cond, {String reason = '条件'}) async {
  final sw = Stopwatch()..start();
  while (!cond()) {
    if (sw.elapsed > const Duration(seconds: 3)) {
      fail('等待$reason超时');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

const _subActual = SubstituteActual(title: '玉米油 4L', qtyText: '2桶');

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  // =========================================================================
  // A. 纯逻辑
  // =========================================================================
  group('数量保守解析 parseQtyText', () {
    test('识别“数字+单位”（可带空格、小数、大小写单位）', () {
      expect(parseQtyText('3盒'), const ParsedQty(3, '盒'));
      expect(parseQtyText('2盒'), const ParsedQty(2, '盒'));
      expect(parseQtyText(' 3 盒 '), const ParsedQty(3, '盒'));
      expect(parseQtyText('1.5kg'), const ParsedQty(1.5, 'kg'));
      expect(parseQtyText('1.5 KG'), const ParsedQty(1.5, 'kg'));
      expect(parseQtyText('3'), const ParsedQty(3, ''));
      expect(parseQtyText('3盒') == parseQtyText('3 盒'), isTrue);
      expect(parseQtyText('1kg') == parseQtyText('1斤'), isFalse);
      expect(parseQtyText('1L') == parseQtyText('1ml'), isFalse);
    });

    test('模糊/复合/非正数一律返回 null，不猜测', () {
      for (final bad in <String?>[
        null,
        '',
        '   ',
        '盒',
        '0盒',
        '-1盒',
        '约3盒',
        '3-4盒',
        '三盒',
        '一盒',
        '3盒装多送1',
        '3盒 多送1',
        '3.盒',
        '3.5.1盒',
      ]) {
        expect(parseQtyText(bad), isNull, reason: '不应解析: $bad');
      }
    });
  });

  group('采购行分类 reuseKindOf', () {
    test('结果在 status 或 kind 任一命中都归类；未知回落 planned', () {
      expect(reuseKindOf(_it('a', 'x', status: 'bought')), ReuseKind.bought);
      expect(reuseKindOf(_it('a', 'x', status: 'partial')), ReuseKind.partial);
      expect(reuseKindOf(_it('a', 'x', status: 'remaining')), ReuseKind.remaining);
      expect(reuseKindOf(_it('a', 'x', status: 'substitute')), ReuseKind.substitute);
      expect(reuseKindOf(_it('a', 'x', kind: 'extra', status: 'extra')), ReuseKind.extra);
      expect(reuseKindOf(_it('a', 'x', kind: 'extra', status: 'planned')), ReuseKind.extra);
      expect(reuseKindOf(_it('a', 'x', status: 'planned')), ReuseKind.planned);
      expect(reuseKindOf(_it('a', 'x', status: 'unknown')), ReuseKind.planned);
      // 兼容 kind 直接给结果值
      expect(reuseKindOf(_it('a', 'x', kind: 'bought', status: 'planned')), ReuseKind.bought);
      expect(reuseKindOf(_it('a', 'x', kind: 'partial', status: 'planned')), ReuseKind.partial);
    });
  });

  group('partial：计划 3 / 实购 2 / 剩余 1（原项仍待购 1 盒）', () {
    final run = _run([
      _ij('r-yog', '酸奶 200g', status: 'partial', qtyText: '3盒', shoppingItemId: 's-yog', planned: 3, purchased: 2, remaining: 1),
    ]);
    final rows = [_row('s-yog', '酸奶 200g', '1盒', claimedBy: 'id:mom', extra: {'price': 12.5})];

    test('默认不选；强制勾选也不产生写入；remaining=1 不会被当成本次要买 1 盒', () {
      var d = _draftOf(run, rows);
      final line = d.lineById('r-yog')!;
      expect(line.kind, ReuseKind.partial);
      expect(line.originalState, ReuseOriginalState.active);
      expect(line.selected, isFalse);
      expect(d.selectedWrites(), isEmpty);
      expect(d.previewHeader, '尚未勾选要复用的商品');
      expect(line.plan.ready, isFalse);
      expect(line.plan.blocker, '清单已有 1 盒 待购；请填写本次待购总量（如 3盒），才会补差额');

      // 即使用户勾选，未填总量仍不写（不会把 remaining=1 当成待购目标）。
      d = d.updateLine('r-yog', (l) => l.copyWith(selected: true));
      expect(d.lineById('r-yog')!.plan.ready, isFalse);
      expect(d.selectedWrites(), isEmpty);

      // 填 1 盒 —— 只有“明确把本次待购总量设为 1 盒”时才会被计算，且判定无需补差额 → 不写。
      d = d.updateLine('r-yog', (l) => l.copyWith(totalInput: '1盒'));
      expect(d.lineById('r-yog')!.plan.ready, isFalse);
      expect(d.lineById('r-yog')!.plan.blocker, '清单已有 1 盒 待购，无需补差额');
      expect(d.selectedWrites(), isEmpty);
    });

    test('显式总量 3 盒 → 补差额 2 盒、更新原项为 3 盒，保留原认领；只写 id/title/qty', () {
      var d = _draftOf(run, rows);
      d = d.updateLine('r-yog', (l) => l.copyWith(totalInput: '3盒'));
      var line = d.lineById('r-yog')!;
      expect(line.selected, isFalse, reason: '填了总量也不会自动勾选');
      expect(line.plan.ready, isTrue);
      expect(
        line.plan.note,
        '已有 1 盒 待购，补差额 2 盒，更新为 3 盒（保留现有认领）',
      );
      expect(d.selectedWrites(), isEmpty);

      d = d.updateLine('r-yog', (l) => l.copyWith(selected: true));
      final writes = d.selectedWrites();
      expect(writes, hasLength(1));
      final w = writes.single;
      expect(w.kind, ShoppingReuseWriteKind.update);
      expect(w.isUpdate, isTrue);
      expect(w.id, 's-yog');
      expect(w.title, '酸奶 200g');
      expect(w.qty, '3盒');
      expect(w.toJson().keys.toSet(), {'kind', 'id', 'title', 'qty'});
      expect(d.previewHeader, '将添加到家庭共享购物清单：更新 1 项、新增 0 项');
      expect(d.previewEffects(), ['更新「酸奶 200g」：数量 1盒 → 3盒（保留当前认领）']);
      // 认领信息只在当前清单行里用于展示/校验，写入指令里没有。
      expect(w.toJson().containsKey('claimed_by'), isFalse);
    });

    test('没填总量/填了非数字 → 阻断；总量低于已有待购量 → 阻断（请直接改清单）', () {
      var d = _draftOf(run, rows);
      d = d.updateLine('r-yog', (l) => l.copyWith(selected: true));
      expect(d.lineById('r-yog')!.plan.blocker, contains('请填写本次待购总量'));
      expect(d.selectedWrites(), isEmpty);

      d = d.updateLine('r-yog', (l) => l.copyWith(totalInput: '三盒'));
      expect(d.lineById('r-yog')!.plan.ready, isFalse);
      expect(d.lineById('r-yog')!.plan.blocker, contains('请填写“数字+单位”'));
      expect(d.selectedWrites(), isEmpty);

      d = d.updateLine('r-yog', (l) => l.copyWith(totalInput: '0.5盒'));
      expect(d.lineById('r-yog')!.plan.ready, isFalse);
      expect(d.lineById('r-yog')!.plan.blocker, contains('总量低于已有待购量'));
      expect(d.selectedWrites(), isEmpty);

      d = d.updateLine('r-yog', (l) => l.copyWith(totalInput: '2 盒'));
      expect(d.lineById('r-yog')!.plan.ready, isTrue);
      expect(d.lineById('r-yog')!.plan.write!.qty, '2盒', reason: '写回总量，不是差额');
    });

    test('原项规格变化（标题不同含规格）→ 标注且不误改原项；明确“作为新项添加”才新增', () {
      final changedRows = [_row('s-yog', '酸奶 400g', '1盒', claimedBy: 'id:mom')];
      var d = _draftOf(run, changedRows);
      var line = d.lineById('r-yog')!;
      expect(line.originalState, ReuseOriginalState.changed);
      expect(line.currentItemId, 's-yog');
      expect(line.selected, isFalse);
      expect(
        line.plan.blocker,
        '原购物项规格已变化（现为“酸奶 400g”）；不会修改原项，如要复用请勾选“作为新项添加”',
      );

      // 只填总量+勾选但未选“作为新项添加” → 不写（即使 selected 被强制置 true）。
      d = d.updateLine('r-yog', (l) => l.copyWith(totalInput: '3盒', selected: true));
      expect(d.lineById('r-yog')!.plan.ready, isFalse);
      expect(d.selectedWrites(), isEmpty);

      // 明确 asNew（未勾选）→ 仍不写。
      d = d.updateLine('r-yog', (l) => l.copyWith(asNew: true, selected: false));
      expect(d.lineById('r-yog')!.plan.ready, isTrue);
      expect(d.lineById('r-yog')!.plan.write!.kind, ShoppingReuseWriteKind.add);
      expect(d.lineById('r-yog')!.plan.write!.id, 'new-1');
      expect(d.selectedWrites(), isEmpty);

      d = d.updateLine('r-yog', (l) => l.copyWith(selected: true));
      final writes = d.selectedWrites();
      expect(writes, hasLength(1));
      final w = writes.single;
      expect(w.isUpdate, isFalse);
      expect(w.id, 'new-1', reason: '不覆盖原项 s-yog');
      expect(w.id, isNot('s-yog'));
      expect(w.title, '酸奶 200g');
      expect(w.qty, '3盒');
      expect(d.previewHeader, '将添加到家庭共享购物清单：更新 0 项、新增 1 项');
      expect(d.previewEffects(), ['新增「酸奶 200g」× 3盒']);
      // 规格仍保留在标题文本中（“酸奶 200g”），不丢规格。
      expect(w.title, contains('200g'));
      expect(d.lineById('r-yog')!.plan.note, '新增“酸奶 200g” × 3 盒（原项已变化，不改原项）');
    });

    test('原项已完成 / 已不在清单 → 标注并禁止误改；作为新项添加还需显式总量', () {
      // 已完成
      var d = _draftOf(run, [_row('s-yog', '酸奶 200g', '1盒', claimedBy: 'id:mom', isDone: 1)]);
      expect(d.lineById('r-yog')!.originalState, ReuseOriginalState.done);
      expect(d.lineById('r-yog')!.selected, isFalse);
      expect(
        d.lineById('r-yog')!.plan.blocker,
        '原购物项已完成；不会修改原项，如要复用请勾选“作为新项添加”',
      );
      // 作为新项添加但没填总量 → 要用户明确输入
      d = d.updateLine('r-yog', (l) => l.copyWith(asNew: true, selected: true, totalInput: ''));
      expect(d.lineById('r-yog')!.plan.ready, isFalse);
      expect(d.lineById('r-yog')!.plan.blocker, contains('请填写本次要购买的总量'));
      expect(d.selectedWrites(), isEmpty);
      d = d.updateLine('r-yog', (l) => l.copyWith(totalInput: '2盒'));
      expect(d.selectedWrites().single.isUpdate, isFalse);
      expect(d.selectedWrites().single.id, 'new-1');
      expect(d.selectedWrites().single.qty, '2盒');

      // 已不在清单（shopping_item_id 找不到）
      d = _draftOf(run, [_row('s-other', '鸡蛋', '10个')]);
      expect(d.lineById('r-yog')!.originalState, ReuseOriginalState.missing);
      expect(d.lineById('r-yog')!.currentItemId, isNull);
      expect(
        d.lineById('r-yog')!.plan.blocker,
        '原购物项已不在家庭清单；不会修改原项，如要复用请勾选“作为新项添加”',
      );
      d = d.updateLine('r-yog', (l) => l.copyWith(asNew: true, selected: true, totalInput: '3盒'));
      expect(d.selectedWrites().single.id, 'new-1');
      expect(d.selectedWrites().single.title, '酸奶 200g');

      // 原项已软删（deleted_at 非空）也视为不在清单
      d = _draftOf(run, [
        _row('s-yog', '酸奶 200g', '1盒', extra: {'deleted_at': '2026-12-26T00:00:00Z'}),
      ]);
      expect(d.lineById('r-yog')!.originalState, ReuseOriginalState.missing);
    });
  });

  group('remaining：已有 X 仍待购，按总量补差', () {
    final run = _run([
      _ij('r-rice', '大米 5kg', status: 'remaining', qtyText: '1袋', shoppingItemId: 's-rice', planned: 3, purchased: 0, remaining: 3),
    ]);
    final rows = [_row('s-rice', '大米 5kg', '1袋', claimedBy: 'id:dad')];

    test('默认不选；填总量 3 袋 → 补差额 2 袋更新为 3 袋（保留原认领）', () {
      var d = _draftOf(run, rows);
      final line = d.lineById('r-rice')!;
      expect(line.kind, ReuseKind.remaining);
      expect(line.originalState, ReuseOriginalState.active);
      expect(line.selected, isFalse);
      expect(line.plan.blocker, '清单已有 1 袋 待购；请填写本次待购总量（如 3袋），如需增加');
      expect(d.selectedWrites(), isEmpty);

      d = d.updateLine('r-rice', (l) => l.copyWith(totalInput: '3袋'));
      expect(d.lineById('r-rice')!.plan.ready, isTrue);
      expect(
        d.lineById('r-rice')!.plan.note,
        '已有 1 袋 待购，补差额 2 袋，更新为 3 袋（保留现有认领）',
      );
      expect(d.selectedWrites(), isEmpty, reason: 'remaining 需用户勾选');

      d = d.updateLine('r-rice', (l) => l.copyWith(selected: true));
      final w = d.selectedWrites().single;
      expect(w.isUpdate, isTrue);
      expect(w.id, 's-rice');
      expect(w.qty, '3袋');

      // 总量 = 已有 → 不用补差
      d = d.updateLine('r-rice', (l) => l.copyWith(totalInput: '1袋'));
      expect(d.lineById('r-rice')!.plan.ready, isFalse);
      expect(d.lineById('r-rice')!.plan.blocker, '清单已有 1 袋 待购，无需补差额');
      expect(d.selectedWrites(), isEmpty);
    });
  });

  group('单位与规格：能解析且单位相同才做总量差额；不同单位不换算、不合并', () {
    test('1.5kg 与已有 0.5kg 同单位可补差；填 750g 单位不同 → 要求明确新增量并另加一项', () {
      final run = _run([
        _ij('r-flour', '面粉 2.5kg', status: 'partial', qtyText: '1.5kg', unit: 'kg', shoppingItemId: 's-flour', planned: 1.5, purchased: 0.5, remaining: 1),
      ]);
      final rows = [_row('s-flour', '面粉 2.5kg', '0.5kg', claimedBy: 'id:mom')];
      var d = _draftOf(run, rows);

      d = d.updateLine('r-flour', (l) => l.copyWith(totalInput: '1.5kg'));
      var line = d.lineById('r-flour')!;
      expect(line.plan.ready, isTrue);
      expect(line.plan.note, '已有 0.5 kg 待购，补差额 1 kg，更新为 1.5 kg（保留现有认领）');
      expect(line.plan.write!.qty, '1.5kg');
      expect(line.needsExplicitAddedInput, isFalse);

      // 填 750g：kg → g 不换算，不猜。
      d = d.updateLine('r-flour', (l) => l.copyWith(totalInput: '750g', selected: true));
      line = d.lineById('r-flour')!;
      expect(line.plan.ready, isFalse);
      expect(line.needsExplicitAddedInput, isTrue);
      expect(
        line.plan.blocker,
        '单位不同（原项 0.5 kg，本次 750 g），不换算；请填写本次要新增的数量（将另加一项，不改原项）',
      );
      expect(d.selectedWrites(), isEmpty, reason: '单位不同且未填新增数量 → 不写');

      // 用户明确输入本次新增数量 → 只新增一项，不改原项。
      d = d.updateLine('r-flour', (l) => l.copyWith(addedInput: '750g'));
      line = d.lineById('r-flour')!;
      expect(line.plan.ready, isTrue);
      expect(line.plan.write!.isUpdate, isFalse);
      expect(line.plan.write!.id, 'new-1');
      expect(line.plan.write!.title, '面粉 2.5kg');
      expect(line.plan.write!.qty, '750g');
      expect(line.plan.note, '新增“面粉 2.5kg” × 750 g（不改原项、不合并不同单位）');
      expect(d.selectedWrites().single.isUpdate, isFalse);
      expect(d.selectedWrites().single.id, isNot('s-flour'));
      expect(d.previewHeader, '将添加到家庭共享购物清单：更新 0 项、新增 1 项');

      // 新增数量也写模糊文本 → 阻断。
      d = d.updateLine('r-flour', (l) => l.copyWith(addedInput: '很多'));
      expect(d.lineById('r-flour')!.plan.ready, isFalse);
      expect(d.selectedWrites(), isEmpty);
    });

    test('原项数量无法解析（如“一盒”）→ 不猜单位，要求明确新增数量并另加一项', () {
      final run = _run([
        _ij('r-yog', '酸奶 200g', status: 'partial', qtyText: '3盒', shoppingItemId: 's-yog', planned: 3, purchased: 2, remaining: 1),
      ]);
      final rows = [_row('s-yog', '酸奶 200g', '一盒', claimedBy: 'id:mom')];
      var d = _draftOf(run, rows);
      d = d.updateLine('r-yog', (l) => l.copyWith(totalInput: '3盒', selected: true));
      var line = d.lineById('r-yog')!;
      expect(line.existingParsed, isNull);
      expect(line.needsExplicitAddedInput, isTrue);
      expect(line.plan.ready, isFalse);
      expect(
        line.plan.blocker,
        '原项现有数量无法解析，不猜单位；请填写本次要新增的数量（不改原项）',
      );
      expect(d.selectedWrites(), isEmpty);

      d = d.updateLine('r-yog', (l) => l.copyWith(addedInput: '2盒'));
      line = d.lineById('r-yog')!;
      expect(line.plan.ready, isTrue);
      expect(line.plan.write!.isUpdate, isFalse);
      expect(line.plan.write!.id, 'new-1');
      expect(line.plan.write!.qty, '2盒');
      expect(d.selectedWrites().single.id, 'new-1');
    });

    test('同名不同单位/规格并列显示、不合并', () {
      final run = _run([
        _ij('r-mb', '牛奶 250ml', status: 'partial', qtyText: '3盒', shoppingItemId: 's-milk-box', planned: 3, purchased: 2, remaining: 1),
        _ij('r-mt', '牛奶 250ml', status: 'partial', qtyText: '3瓶', shoppingItemId: 's-milk-bottle', planned: 3, purchased: 2, remaining: 1),
        _ij('r-m5', '牛奶 500ml', status: 'partial', qtyText: '2盒', shoppingItemId: 's-milk-500', planned: 2, purchased: 1, remaining: 1),
      ]);
      final rows = [
        _row('s-milk-box', '牛奶 250ml', '1盒', claimedBy: 'id:mom'),
        _row('s-milk-bottle', '牛奶 250ml', '1瓶', claimedBy: 'id:dad'),
        _row('s-milk-500', '牛奶 500ml', '1盒'),
      ];
      var d = _draftOf(run, rows);
      expect(d.lines, hasLength(3), reason: '同名不同单位/规格各自一行，不合并');
      expect(d.lines.map((l) => l.item.id).toList(), ['r-mb', 'r-mt', 'r-m5']);
      expect(d.lines.every((l) => !l.selected), isTrue);
      expect(d.selectedWrites(), isEmpty);

      // 盒 的这行填 3盒：只能匹配到 s-milk-box。
      d = d.updateLine('r-mb', (l) => l.copyWith(totalInput: '3盒'));
      final boxLine = d.lineById('r-mb')!;
      expect(boxLine.plan.ready, isTrue);
      expect(boxLine.plan.write!.id, 's-milk-box');
      expect(boxLine.plan.write!.qty, '3盒');
      expect(boxLine.plan.note, contains('补差额 2 盒'));
      // 其他两行完全不受影响。
      expect(d.lineById('r-mt')!.plan.ready, isFalse);
      expect(d.lineById('r-mt')!.plan.write, isNull);
      expect(d.lineById('r-m5')!.plan.ready, isFalse);
      expect(d.lineById('r-m5')!.plan.write, isNull);

      // 瓶 的行填 3瓶 → 匹配 s-milk-bottle，数量单位“瓶”。
      d = d.updateLine('r-mt', (l) => l.copyWith(totalInput: '3瓶'));
      expect(d.lineById('r-mt')!.plan.ready, isTrue);
      expect(d.lineById('r-mt')!.plan.write!.id, 's-milk-bottle');
      expect(d.lineById('r-mt')!.plan.write!.qty, '3瓶');

      // 把“盒”行的总量填成“3瓶”：单位不同 → 不能套到任何已有项，只能另加新项。
      d = d.updateLine('r-mb', (l) => l.copyWith(totalInput: '3瓶', addedInput: '3瓶'));
      expect(d.lineById('r-mb')!.needsExplicitAddedInput, isTrue);
      expect(d.lineById('r-mb')!.plan.write!.isUpdate, isFalse);
      expect(d.lineById('r-mb')!.plan.write!.id, isNot('s-milk-bottle'));
      expect(d.lineById('r-mb')!.plan.write!.id, isNot('s-milk-box'));

      // 恢复 3盒，两行都勾选 → 两条 update 各自指向自己的原项。
      d = d.updateLine('r-mb', (l) => l.copyWith(totalInput: '3盒', selected: true));
      d = d.updateLine('r-mt', (l) => l.copyWith(selected: true));
      final writes = d.selectedWrites();
      expect(writes, hasLength(2));
      expect(writes.map((w) => w.id).toSet(), {'s-milk-box', 's-milk-bottle'});
      expect(writes.every((w) => w.isUpdate), isTrue);
      expect(d.previewHeader, '将添加到家庭共享购物清单：更新 2 项、新增 0 项');
      // 规格保留在标题文本中，不丢。
      expect(writes.map((w) => w.title).toSet(), {'牛奶 250ml'});

      // 同为“牛奶”但规格不同的第三行（牛奶 500ml / 1盒）填 2盒 → 补差额 1 盒，写回标题保留 500ml。
      d = d.updateLine('r-m5', (l) => l.copyWith(totalInput: '2盒'));
      expect(d.lineById('r-m5')!.plan.ready, isTrue);
      expect(d.lineById('r-m5')!.plan.write!.id, 's-milk-500');
      expect(d.lineById('r-m5')!.plan.write!.title, '牛奶 500ml');
      expect(d.lineById('r-m5')!.plan.write!.qty, '2盒');
    });
  });

  group('bought：买齐项可选，默认仅“原项仍可更新”的买齐项勾选', () {
    final run = _run([
      _ij('r-ok', '牛奶 250ml', status: 'bought', qtyText: '2盒', shoppingItemId: 's-milk', planned: 2, purchased: 2),
    ]);

    test('原项仍待购同标题 → 默认勾选，可取消；写入原项数量（只带 id/title/qty）', () {
      var d = _draftOf(run, [_row('s-milk', '牛奶 250ml', '1盒', claimedBy: 'id:mom')]);
      var line = d.lineById('r-ok')!;
      expect(line.kind, ReuseKind.bought);
      expect(line.originalState, ReuseOriginalState.active);
      expect(line.selected, isTrue, reason: '买齐项可选，默认勾选方便复用');
      var writes = d.selectedWrites();
      expect(writes, hasLength(1));
      expect(writes.single.isUpdate, isTrue);
      expect(writes.single.id, 's-milk');
      expect(writes.single.title, '牛奶 250ml');
      expect(writes.single.qty, '2盒');
      expect(line.plan.note, '更新原购物项“牛奶 250ml”的数量为 2盒（保留现有认领）');
      expect(d.previewHeader, '将添加到家庭共享购物清单：更新 1 项、新增 0 项');
      expect(d.previewEffects(), ['更新「牛奶 250ml」：数量 1盒 → 2盒（保留当前认领）']);

      // 取消勾选 → 不写。
      d = d.updateLine('r-ok', (l) => l.copyWith(selected: false));
      expect(d.selectedWrites(), isEmpty);
      expect(d.previewHeader, '尚未勾选要复用的商品');
      expect(d.lineById('r-ok')!.plan.ready, isTrue);
    });

    test('原项不在/已完成/规格变化 → 默认不选、不写；勾“作为新项添加”后为新增项', () {
      // 不在
      var d = _draftOf(run, [_row('s-other', '鸡蛋', '10个')]);
      expect(d.lineById('r-ok')!.originalState, ReuseOriginalState.missing);
      expect(d.lineById('r-ok')!.selected, isFalse);
      expect(d.selectedWrites(), isEmpty);
      expect(d.lineById('r-ok')!.plan.blocker, contains('原购物项已不在家庭清单'));
      d = d.updateLine('r-ok', (l) => l.copyWith(asNew: true));
      expect(d.lineById('r-ok')!.plan.ready, isTrue);
      expect(d.lineById('r-ok')!.plan.write!.isUpdate, isFalse);
      expect(d.lineById('r-ok')!.plan.write!.id, 'new-1');
      expect(d.lineById('r-ok')!.selected, isFalse);
      expect(d.selectedWrites(), isEmpty);
      d = d.updateLine('r-ok', (l) => l.copyWith(selected: true));
      final add = d.selectedWrites().single;
      expect(add.isUpdate, isFalse);
      expect(add.id, 'new-1');
      expect(add.title, '牛奶 250ml');
      expect(add.qty, '2盒');

      // 已完成
      d = _draftOf(run, [_row('s-milk', '牛奶 250ml', '1盒', isDone: 1)]);
      expect(d.lineById('r-ok')!.originalState, ReuseOriginalState.done);
      expect(d.lineById('r-ok')!.selected, isFalse);
      expect(d.selectedWrites(), isEmpty);
      expect(d.lineById('r-ok')!.plan.blocker, '原购物项已完成；不会修改原项，如要复用请勾选“作为新项添加”');

      // 规格变化（同名不同规格）
      d = _draftOf(run, [_row('s-milk', '牛奶 500ml', '1盒')]);
      expect(d.lineById('r-ok')!.originalState, ReuseOriginalState.changed);
      expect(d.lineById('r-ok')!.selected, isFalse);
      expect(d.selectedWrites(), isEmpty);
      expect(d.lineById('r-ok')!.plan.blocker, contains('规格已变化（现为“牛奶 500ml”）'));
    });

    test('qty_text 缺失时按 purchased/planned + 单位回退；标题空白不可写', () {
      var d = _draftOf(
        _run([
          _ij('r-ok', '牛奶 250ml', status: 'bought', qtyText: null, unit: '盒', shoppingItemId: 's-milk', planned: 2, purchased: 2),
        ]),
        [_row('s-milk', '牛奶 250ml', '1盒')],
      );
      expect(d.lineById('r-ok')!.plan.ready, isTrue);
      expect(d.lineById('r-ok')!.plan.write!.qty, '2盒');

      d = _draftOf(
        _run([
          _ij('r-ok', '   ', status: 'bought', qtyText: '2盒', shoppingItemId: 's-x'),
        ]),
        [],
      );
      expect(d.lineById('r-ok')!.plan.ready, isFalse);
      expect(d.lineById('r-ok')!.plan.blocker, '商品名称缺失');
    });
  });

  group('substitute：必须确认实际购得规格后才能勾选，默认不选；新增的是实际替代品', () {
    final run = _run([
      _ij('r-oil', '花生油 5L', status: 'substitute', qtyText: '1桶', shoppingItemId: 's-oil', planned: 1, substitute: 1),
    ]);

    test('未确认不可勾/不写；确认后也不自动勾选；勾选后新增实际替代品的名称与数量', () {
      var d = _draftOf(run, [], actuals: {'r-oil': _subActual});
      var line = d.lineById('r-oil')!;
      expect(line.kind, ReuseKind.substitute);
      expect(line.originalState, ReuseOriginalState.missing, reason: '替代品永远新增，不匹配原项');
      expect(line.selected, isFalse);
      expect(line.substituteConfirmed, isFalse);
      expect(line.substituteActual!.title, '玉米油 4L');
      expect(line.substituteActual!.qtyText, '2桶');
      expect(line.plan.ready, isFalse);
      expect(line.plan.blocker, '请先核对并勾选“已确认替代品规格”');
      expect(d.selectedWrites(), isEmpty);

      // 未确认时即使 selected 被强制设为 true 也不产生写入。
      d = d.updateLine('r-oil', (l) => l.copyWith(selected: true));
      expect(d.selectedWrites(), isEmpty);

      // 确认规格：不会自动勾选。
      d = d.updateLine('r-oil', (l) => l.copyWith(substituteConfirmed: true, selected: false));
      line = d.lineById('r-oil')!;
      expect(line.plan.ready, isTrue);
      expect(line.plan.write!.isUpdate, isFalse);
      expect(line.plan.write!.id, 'new-1');
      expect(line.plan.write!.title, '玉米油 4L');
      expect(line.plan.write!.qty, '2桶');
      expect(line.plan.note, '新增替代品“玉米油 4L” × 2桶');
      expect(line.selected, isFalse);
      expect(d.selectedWrites(), isEmpty);

      // 勾选 → 新增实际替代品（不是计划品“花生油 5L/1桶”）。
      d = d.updateLine('r-oil', (l) => l.copyWith(selected: true));
      final w = d.selectedWrites().single;
      expect(w.title, '玉米油 4L');
      expect(w.title, isNot(contains('花生油')));
      expect(w.qty, '2桶');
      expect(w.id, isNot('s-oil'));
      expect(d.previewHeader, '将添加到家庭共享购物清单：更新 0 项、新增 1 项');
      expect(d.previewEffects(), ['新增「玉米油 4L」× 2桶']);

      // 取消确认会自动取消勾选 → 不写。
      d = d.updateLine('r-oil', (l) => l.copyWith(substituteConfirmed: false, selected: false));
      expect(d.selectedWrites(), isEmpty);
    });

    test('未取到实际购得明细（null / 空白）→ 无法确认、无法勾选、无法写', () {
      var d = _draftOf(run, []);
      expect(d.lineById('r-oil')!.substituteActual, isNull);
      expect(d.lineById('r-oil')!.plan.ready, isFalse);
      expect(d.lineById('r-oil')!.plan.blocker, '未能读取上次实际购得的替代品名称/数量，请手工添加');
      d = d.updateLine('r-oil', (l) => l.copyWith(substituteConfirmed: true, selected: true));
      expect(d.lineById('r-oil')!.plan.ready, isFalse);
      expect(d.selectedWrites(), isEmpty);
      expect(d.previewHeader, '尚未勾选要复用的商品');

      // 空白 title / 空白 qty 不可用。
      for (final bad in const [
        SubstituteActual(title: '  ', qtyText: '2桶'),
        SubstituteActual(title: '玉米油 4L', qtyText: ' '),
      ]) {
        d = _draftOf(run, [], actuals: {'r-oil': bad});
        expect(d.lineById('r-oil')!.substituteActual!.isUsable, isFalse);
        expect(d.lineById('r-oil')!.plan.ready, isFalse);
        d = d.updateLine('r-oil', (l) => l.copyWith(substituteConfirmed: true, selected: true));
        expect(d.selectedWrites(), isEmpty);
      }
    });
  });

  group('extra：临时加购默认不选，勾选后才新增', () {
    final run = _run([
      _ij('r-tissue', '纸巾', kind: 'extra', status: 'extra', qtyText: '1提', planned: 0, purchased: 1),
      _ij('r-yog', '酸奶 200g', status: 'partial', qtyText: '3盒', shoppingItemId: 's-yog', planned: 3, purchased: 2, remaining: 1),
    ]);

    test('extra 默认不选且不影响其他行；勾选后按上次购得数量新增', () {
      var d = _draftOf(run, [_row('s-yog', '酸奶 200g', '1盒')]);
      var line = d.lineById('r-tissue')!;
      expect(line.kind, ReuseKind.extra);
      expect(line.originalState, ReuseOriginalState.missing);
      expect(line.selected, isFalse);
      expect(line.needsAsNewChoice, isFalse, reason: 'extra 本身就是新增，不需要“作为新项添加”');
      expect(line.plan.ready, isTrue);
      expect(line.plan.note, '新增临时加购“纸巾” × 1提（默认不选）');
      expect(d.selectedWrites(), isEmpty);

      d = d.updateLine('r-tissue', (l) => l.copyWith(selected: true));
      final writes = d.selectedWrites();
      expect(writes, hasLength(1));
      final w = writes.single;
      expect(w.isUpdate, isFalse);
      expect(w.id, 'new-1');
      expect(w.title, '纸巾');
      expect(w.qty, '1提');
      expect(d.previewHeader, '将添加到家庭共享购物清单：更新 0 项、新增 1 项');
      expect(d.previewEffects(), ['新增「纸巾」× 1提']);
      // partial 行仍然没选。
      expect(d.lineById('r-yog')!.selected, isFalse);

      d = d.updateLine('r-tissue', (l) => l.copyWith(selected: false));
      expect(d.selectedWrites(), isEmpty);
    });

    test('extra 标题缺失/数量缺失不可写', () {
      var d = _draftOf(
        _run([
          _ij('r-x', '', kind: 'extra', status: 'extra', qtyText: '1提'),
        ]),
        [],
      );
      expect(d.lineById('r-x')!.plan.ready, isFalse);
      expect(d.lineById('r-x')!.plan.blocker, '商品名称缺失');

      d = _draftOf(
        _run([
          _ij('r-x', '纸巾', kind: 'extra', status: 'extra', qtyText: null, planned: 0, purchased: 0),
        ]),
        [],
      );
      expect(d.lineById('r-x')!.plan.ready, isFalse);
      expect(d.lineById('r-x')!.plan.blocker, '数量缺失，请手工添加');
    });
  });

  group('草稿整体：只写勾选项、每目标只写一次、不复制认领/金额/凭证/完成状态', () {
    test('混合勾选 → selectedWrites 仅含勾选且就绪的行，按目标 id 去重，顺序稳定', () {
      final run = _run([
        _ij('r-b1', '牛奶 250ml', status: 'bought', qtyText: '2盒', shoppingItemId: 's-milk', planned: 2, purchased: 2),
        _ij('r-p1', '酸奶 200g', status: 'partial', qtyText: '3盒', shoppingItemId: 's-yog', planned: 3, purchased: 2, remaining: 1),
        _ij('r-s1', '花生油 5L', status: 'substitute', qtyText: '1桶', shoppingItemId: 's-oil', planned: 1, substitute: 1),
        _ij('r-e1', '纸巾', kind: 'extra', status: 'extra', qtyText: '1提'),
        _ij('r-r1', '大米 5kg', status: 'remaining', qtyText: '1袋', shoppingItemId: 's-rice', planned: 3, remaining: 3),
      ]);
      final rows = [
        _row('s-milk', '牛奶 250ml', '1盒', claimedBy: 'id:dad', extra: {'price': 9.9, 'receipt_id': 'old-receipt', 'is_done': 0}),
        _row('s-yog', '酸奶 200g', '1盒', claimedBy: 'id:mom', extra: {'price': 12.5, 'receipt_id': 'old-receipt', 'is_done': 0}),
        _row('s-rice', '大米 5kg', '1袋', claimedBy: 'id:me', extra: {'price': 59.0, 'receipt_id': 'old-receipt', 'is_done': 0}),
      ];
      var d = _draftOf(run, rows, actuals: {'r-s1': _subActual});
      // 默认只选了买齐且 active 的 r-b1。
      expect(d.selectedWrites().map((w) => w.id).toList(), ['s-milk']);

      // 取消买齐项；partial 不填总量、替代不确认、extra 不勾、remaining 只填总量不勾。
      d = d.updateLine('r-b1', (l) => l.copyWith(selected: false));
      d = d.updateLine('r-p1', (l) => l.copyWith(totalInput: '3盒', selected: false));
      d = d.updateLine('r-s1', (l) => l.copyWith(substituteConfirmed: true, selected: false));
      d = d.updateLine('r-e1', (l) => l.copyWith(selected: false));
      d = d.updateLine('r-r1', (l) => l.copyWith(totalInput: '3袋', selected: false));
      expect(d.selectedWrites(), isEmpty);
      expect(d.previewHeader, '尚未勾选要复用的商品');
      expect(d.previewEffects(), isEmpty);

      // 只勾 extra + partial。
      d = d.updateLine('r-e1', (l) => l.copyWith(selected: true));
      d = d.updateLine('r-p1', (l) => l.copyWith(selected: true));
      var writes = d.selectedWrites();
      expect(writes.map((w) => w.id).toList(), hasLength(2));
      // 顺序与清单行顺序一致：partial(酸奶) 在前，extra(纸巾) 在后。
      expect(writes[0].isUpdate, isTrue);
      expect(writes[0].id, 's-yog');
      expect(writes[0].qty, '3盒');
      expect(writes[1].isUpdate, isFalse);
      expect(writes[1].title, '纸巾');
      expect(writes[1].qty, '1提');
      expect(writes.any((w) => w.id == 's-milk' || w.id == 's-rice' || w.title == '玉米油 4L'), isFalse);
      // 每条写入只有商品/规格/数量（+目标 id）；不带认领、价格、凭证、完成状态。
      for (final w in writes) {
        expect(w.toJson().keys.toSet(), {'kind', 'id', 'title', 'qty'});
        expect(w.toJson().values.where((v) => v.toString().contains('old-receipt')), isEmpty);
        expect(w.toJson().values.where((v) => v.toString().contains('id:')), isEmpty);
      }
      expect(d.previewHeader, '将添加到家庭共享购物清单：更新 1 项、新增 1 项');
      expect(d.previewEffects(), [
        '更新「酸奶 200g」：数量 1盒 → 3盒（保留当前认领）',
        '新增「纸巾」× 1提',
      ]);

      // 新项 id 在草稿生成时固定，重复取 selectedWrites 不会变。
      final again = d.selectedWrites();
      expect(again.map((w) => w.id).toList(), writes.map((w) => w.id).toList());
      // 新增指令的 id 来自草稿生成时固定的 new-*；更新指令仍用原项 id。
      expect(writes.first.id, 's-yog');
      expect(writes.last.id, startsWith('new-'));

      // 全部勾选（替代确认 + 剩余填总量 + 买齐勾上）→ 5 条，各自独立。
      d = d.updateLine('r-b1', (l) => l.copyWith(selected: true));
      d = d.updateLine('r-s1', (l) => l.copyWith(selected: true));
      d = d.updateLine('r-r1', (l) => l.copyWith(selected: true));
      writes = d.selectedWrites();
      expect(writes, hasLength(5));
      // new-1/2 属于买齐/partial 行（走 update 原项 id）；替代/加购行固定为 new-3/new-4。
      expect(writes.map((w) => w.id).toSet(), {'s-milk', 's-yog', 'new-3', 'new-4', 's-rice'});
      expect(d.previewHeader, '将添加到家庭共享购物清单：更新 3 项、新增 2 项');
    });
  });

  group('差异 shoppingListDiff 与清单指纹', () {
    final base = [
      _row('s-1', '牛奶 250ml', '2盒', claimedBy: 'id:dad'),
      _row('s-2', '酸奶 200g', '1盒', claimedBy: 'id:mom'),
      _row('s-3', '鸡蛋', '10个'),
    ];

    test('无变化 → 空；新增/移除/改名/改量/完成/认领变化都能读出来', () {
      expect(shoppingListDiff(base, base.map((r) => Map<String, dynamic>.from(r)).toList()), isEmpty);

      expect(
        shoppingListDiff(base, [
          ...base,
          _row('s-4', '面包', '1袋'),
        ]),
        ['新增「面包」'],
      );
      expect(shoppingListDiff(base, base.sublist(1)), ['移除「牛奶 250ml」']);

      final changed = [
        _row('s-1', '牛奶 250ml', '2盒', claimedBy: 'id:dad'),
        _row('s-2', '酸奶 200g', '1盒', claimedBy: 'id:me'),
        _row('s-3', '土鸡蛋', '12个', isDone: 1),
      ];
      expect(
        shoppingListDiff(base, changed),
        ['「酸奶 200g」认领已变化', '名称由「鸡蛋」改为「土鸡蛋」，「土鸡蛋」数量 10个 → 12个，「土鸡蛋」已完成'],
      );

      final more = [
        _row('s-1', '牛奶 250ml', '2盒', claimedBy: 'id:dad'),
        _row('s-2', '酸奶 200g', '2盒', claimedBy: 'id:mom'),
        _row('s-3', '鸡蛋', '10个'),
        _row('s-5', '面包', '1袋'),
      ];
      expect(
        shoppingListDiff(base, more),
        ['新增「面包」', '「酸奶 200g」数量 1盒 → 2盒'],
      );
    });

    test('指纹对新增/改量/完成/认领/删除敏感；与行顺序无关', () {
      final f = shoppingListFingerprint(base);
      expect(shoppingListFingerprint(base.reversed.toList()), f);
      expect(shoppingListFingerprint([...base, _row('s-9', '面包', '1袋')]), isNot(f));
      expect(shoppingListFingerprint([_row('s-1', '牛奶 250ml', '3盒', claimedBy: 'id:dad'), ...base.sublist(1)]), isNot(f));
      expect(shoppingListFingerprint([_row('s-1', '牛奶 250ml', '2盒', claimedBy: 'id:dad', isDone: 1), ...base.sublist(1)]), isNot(f));
      expect(shoppingListFingerprint([_row('s-1', '牛奶 250ml', '2盒', claimedBy: 'id:mom'), ...base.sublist(1)]), isNot(f));
      expect(shoppingListFingerprint([_row('s-1', '牛奶 250ml', '2盒', claimedBy: 'id:dad', extra: {'deleted_at': 'x'}), ...base.sublist(1)]), isNot(f));
    });
  });

  group('本机关闭偏好（只存非敏感布尔值）', () {
    test('默认未关闭；按 scope 保存/恢复，不写任何家庭数据；空 scope 用无分区 key', () async {
      SharedPreferences.setMockInitialValues(<String, Object>{});
      const scope = 'http://127.0.0.1:9#me';
      expect(await loadPurchaseReuseEntryHidden(scope), isFalse);
      expect(purchaseReuseEntryPrefsKey(scope), 'purchase_reuse_entry_hidden_v1::http://127.0.0.1:9#me');
      expect(purchaseReuseEntryPrefsKey(null), kPurchaseReuseEntryPrefsPrefix);
      expect(purchaseReuseEntryPrefsKey('  '), kPurchaseReuseEntryPrefsPrefix);

      await savePurchaseReuseEntryHidden(scope, true);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys().toSet(), {purchaseReuseEntryPrefsKey(scope)});
      expect(prefs.getBool(purchaseReuseEntryPrefsKey(scope)), isTrue);
      expect(await loadPurchaseReuseEntryHidden(scope), isTrue);
      // 只影响当前分区；其他账号/服务器不受影响。
      expect(await loadPurchaseReuseEntryHidden('http://127.0.0.1:9#other'), isFalse);
      expect(await loadPurchaseReuseEntryHidden(null), isFalse);

      await savePurchaseReuseEntryHidden(scope, false);
      expect(prefs.getKeys(), isEmpty);
      expect(await loadPurchaseReuseEntryHidden(scope), isFalse);

      // 无 scope 的默认 key 也能单独保存。
      await savePurchaseReuseEntryHidden(null, true);
      expect(await loadPurchaseReuseEntryHidden(null), isTrue);
      expect(await loadPurchaseReuseEntryHidden(''), isTrue);
      expect(await loadPurchaseReuseEntryHidden(scope), isFalse);
      expect(prefs.getKeys().toSet(), {kPurchaseReuseEntryPrefsPrefix});
    });
  });

  // =========================================================================
  // B. Repository（fake API 客户端，不触网）
  // =========================================================================
  group('PurchaseReuseRepository', () {
    ShoppingRun matchedRun() => _run([
          _ij('r-oil', '花生油 5L', status: 'substitute', qtyText: '1桶', shoppingItemId: 's-oil', planned: 1, substitute: 1),
          _ij('r-egg', '鸡蛋', status: 'bought', qtyText: '10个', shoppingItemId: 's-egg', planned: 10, purchased: 10),
        ], receiptId: 'rc-1');

    test('fetchRecent：GET /api/purchase-flow/shopping-runs/recent，run=null → null', () async {
      final api = _ReuseApi();
      api.jsonByPath[PurchaseReuseRepository.recentPath] = {'run': null};
      final repo = PurchaseReuseRepository(_TestState(api));
      expect(await repo.fetchRecent(), isNull);
      expect(api.requested, ['GET /api/purchase-flow/shopping-runs/recent']);
    });

    test('fetchRecent：matched 且未撤销 → 解析标题/产物行', () async {
      final api = _ReuseApi();
      api.jsonByPath[PurchaseReuseRepository.recentPath] = {'run': matchedRun().toJsonViewForTest()};
      final repo = PurchaseReuseRepository(_TestState(api));
      final run = await repo.fetchRecent();
      expect(run, isNotNull);
      expect(run!.runId, 'run-1');
      expect(run.title, '周末采购');
      expect(run.items, hasLength(2));
      expect(reuseKindOf(run.items[0]), ReuseKind.substitute);
      expect(run.items[0].shoppingItemId, 's-oil');
      expect(reuseKindOf(run.items[1]), ReuseKind.bought);
      expect(run.receiptId, 'rc-1');
    });

    test('fetchRecent：非 matched / 已撤销 / 空 run_id → null（不当作可用记录）', () async {
      for (final variant in <Map<String, dynamic>>[
        {'run': _run([], status: 'open')},
        {'run': _run([], status: 'undone')},
        {'run': {'run_id': '  ', 'title': 'x', 'status': 'matched', 'items': []}},
      ]) {
        final api = _ReuseApi();
        api.jsonByPath[PurchaseReuseRepository.recentPath] = variant;
        final repo = PurchaseReuseRepository(_TestState(api));
        expect(await repo.fetchRecent(), isNull);
      }
      final undoneApi = _ReuseApi();
      undoneApi.jsonByPath[PurchaseReuseRepository.recentPath] = {
        'run': {'run_id': 'run-u', 'title': 'x', 'status': 'matched', 'undone_at': '2026-12-26T10:00:00Z', 'items': []},
      };
      expect(await PurchaseReuseRepository(_TestState(undoneApi)).fetchRecent(), isNull);
    });

    test('fetchRecent：网络/鉴权异常向上抛，由页面轻提示并保留手工入口', () async {
      final api = _ReuseApi()..failingPaths.add(PurchaseReuseRepository.recentPath);
      final repo = PurchaseReuseRepository(_TestState(api));
      await expectLater(repo.fetchRecent(), throwsA(isA<ApiException>()));
    });

    test('fetchSubstituteActuals：读收据 payload.items，按 substitute_for_shopping_item_id 取实际购得名称/数量', () async {
      final api = _ReuseApi();
      api.jsonByPath['/api/purchase-flow/receipts/rc-1'] = {
        'receipt_id': 'rc-1',
        'status': 'committed',
        'payload': {
          'items': [
            {'title': '玉米油 4L', 'qty': '2桶', 'substitute_for_shopping_item_id': 's-oil', 'price': 99.5},
            {'title': '鸡蛋', 'qty': '10个', 'price': 12.0},
            {'title': '不对应其它替代品', 'qty': '1份', 'substitute_for_shopping_item_id': 's-bread'},
            {'title': '', 'qty': '2桶', 'substitute_for_shopping_item_id': 's-oil'},
          ],
        },
      };
      final repo = PurchaseReuseRepository(_TestState(api));
      final run = matchedRun();
      final actuals = await repo.fetchSubstituteActuals(run);
      expect(actuals.keys.toList(), ['r-oil']);
      expect(actuals['r-oil']!.title, '玉米油 4L');
      expect(actuals['r-oil']!.qtyText, '2桶');
      expect(actuals['r-oil']!.isUsable, isTrue);
      expect(api.requested, ['GET /api/purchase-flow/receipts/rc-1']);
    });

    test('fetchSubstituteActuals：没有替代品 / 无 receipt_id → 不请求；合并输出也只在替代行命中时取', () async {
      final api = _ReuseApi();
      final repo = PurchaseReuseRepository(_TestState(api));
      final noSub = _run([
        _ij('r-egg', '鸡蛋', status: 'bought', qtyText: '10个', shoppingItemId: 's-egg', planned: 10, purchased: 10),
      ], receiptId: 'rc-1');
      expect(await repo.fetchSubstituteActuals(noSub), isEmpty);
      final noReceipt = _run([
        _ij('r-oil', '花生油 5L', status: 'substitute', qtyText: '1桶', shoppingItemId: 's-oil', planned: 1, substitute: 1),
      ]);
      expect(await repo.fetchSubstituteActuals(noReceipt), isEmpty);
      expect(api.requested, isEmpty);
    });

    test('fetchSubstituteActuals：收据读取失败/缺明细 → 返回空 map（不抛、不影响其它类型）', () async {
      final api = _ReuseApi()..failingPaths.add('/api/purchase-flow/receipts/rc-1');
      final repo = PurchaseReuseRepository(_TestState(api));
      expect(await repo.fetchSubstituteActuals(matchedRun()), isEmpty);

      final api2 = _ReuseApi();
      api2.jsonByPath['/api/purchase-flow/receipts/rc-1'] = {
        'receipt_id': 'rc-1',
        'payload': {'items': []},
      };
      expect(await PurchaseReuseRepository(_TestState(api2)).fetchSubstituteActuals(matchedRun()), isEmpty);
    });
  });

  // =========================================================================
  // C. 真实 AppState 写入路径（fake client）
  // =========================================================================
  group('AppState.applyShoppingReuseWrites', () {
    test('partial 显式总量 3 盒：更新原项为 3 盒，只发 id/title/qty，保留原认领/其它字段，不新增不写凭证', () async {
      final api = _ReuseApi();
      final original = _row('s-yog', '酸奶 200g', '1盒', claimedBy: 'id:mom', extra: {
        'price': 12.5,
        'amount': 39.9,
        'receipt_id': 'old-receipt',
        'txn_id': 'old-txn',
      });
      api.store['shopping'] = {'s-yog': Map<String, dynamic>.from(original)};
      final state = _TestState(api)
        ..shopping = [
          Map<String, dynamic>.from(original),
          _row('s-milk', '牛奶 250ml', '1盒'),
        ];
      final run = _run([
        _ij('r-yog', '酸奶 200g', status: 'partial', qtyText: '3盒', shoppingItemId: 's-yog', planned: 3, purchased: 2, remaining: 1),
        _ij('r-bread', '面包', status: 'bought', qtyText: '2个', shoppingItemId: 's-bread', planned: 2, purchased: 2),
        _ij('r-oil', '花生油 5L', status: 'substitute', qtyText: '1桶', shoppingItemId: 's-oil', planned: 1, substitute: 1),
        _ij('r-extra', '纸巾', kind: 'extra', status: 'extra', qtyText: '1提'),
      ]);
      var draft = _draftOf(run, List<Map<String, dynamic>>.from(state.shopping), actuals: {'r-oil': _subActual});
      draft = draft.updateLine('r-yog', (l) => l.copyWith(totalInput: '3盒', selected: true));
      final writes = draft.selectedWrites();
      expect(writes, hasLength(1));
      // 取消（还没确认）→ 零写入。
      expect(api.upserts, isEmpty);
      expect(state.outbox.entries.where((e) => e.resource == 'shopping'), isEmpty);

      final result = await state.applyShoppingReuseWrites(
        ShoppingReuseBatch(baseFingerprint: draft.baseFingerprint, writes: writes),
      );
      expect(result.status, ShoppingReuseWriteStatus.done, reason: result.toString());
      expect(result.written, 1);
      expect(result.isDone, isTrue);

      expect(api.upserts, hasLength(1));
      final (resource, payload) = api.upserts.single;
      expect(resource, 'shopping');
      expect(payload.keys.toSet(), {'id', 'title', 'qty'});
      expect(payload['id'], 's-yog');
      expect(payload['title'], '酸奶 200g');
      expect(payload['qty'], '3盒');
      for (final forbidden in const [
        'claimed_by',
        'is_done',
        'price',
        'amount',
        'receipt_id',
        'txn_id',
        'paid_cents',
        'paid_amount',
        'completed',
      ]) {
        expect(payload.containsKey(forbidden), isFalse, reason: '不应发送 $forbidden');
      }

      // 本地列表：数量更新、认领与其它字段保留、没有新增项。
      expect(state.shopping.map((r) => r['id']).toList(), ['s-yog', 's-milk']);
      expect(state.shopping, hasLength(2));
      final local = state.shopping.firstWhere((r) => r['id'] == 's-yog');
      expect(local['qty'], '3盒');
      expect(local['title'], '酸奶 200g');
      expect(local['claimed_by'], 'id:mom');
      expect(local['price'], 12.5);
      expect(local['receipt_id'], 'old-receipt');
      expect(local['is_done'], 0);

      // fake 服务端按 id 合并：认领/金额/凭证全部保留。
      final stored = api.store['shopping']!['s-yog']!;
      expect(stored['qty'], '3盒');
      expect(stored['title'], '酸奶 200g');
      expect(stored['claimed_by'], 'id:mom');
      expect(stored['price'], 12.5);
      expect(stored['receipt_id'], 'old-receipt');
      expect(stored['amount'], 39.9);
      // 未勾选的买齐/替代/加购项一个都没写。
      expect(api.store['shopping']!.keys.toSet(), {'s-yog'});
      expect(state.outbox.entries.where((e) => e.resource == 'shopping'), isEmpty);
    });

    test('只写勾选项：部分勾选时其余不新增；新增只带商品/规格/数量/添加人/未完成，不复制旧认领金额凭证', () async {
      final api = _ReuseApi();
      final state = _TestState(api)
        ..shopping = [
          _row('s-yog', '酸奶 200g', '1盒', claimedBy: 'id:mom', extra: {'price': 12.5, 'receipt_id': 'old-receipt'}),
          _row('s-bread2', '面包', '2个', claimedBy: 'id:dad', extra: {'price': 8.0}),
        ];
      final run = _run([
        _ij('r-bread2', '面包', status: 'bought', qtyText: '2个', shoppingItemId: 's-bread2', planned: 2, purchased: 2),
        _ij('r-bread', '鸡蛋', status: 'bought', qtyText: '10个', shoppingItemId: 's-bread', planned: 10, purchased: 10),
        _ij('r-oil', '花生油 5L', status: 'substitute', qtyText: '1桶', shoppingItemId: 's-oil', planned: 1, substitute: 1),
        _ij('r-extra', '纸巾', kind: 'extra', status: 'extra', qtyText: '1提', planned: 0, purchased: 1),
        _ij('r-yog', '酸奶 200g', status: 'partial', qtyText: '3盒', shoppingItemId: 's-yog', planned: 3, purchased: 2, remaining: 1),
      ]);
      var draft = _draftOf(run, List<Map<String, dynamic>>.from(state.shopping), actuals: {'r-oil': _subActual});
      // 默认仅 r-bread2 勾选（唯一买齐且原项仍待购）。
      expect(draft.selectedWrites().map((w) => w.id).toList(), ['s-bread2']);

      draft = draft
          .updateLine('r-bread2', (l) => l.copyWith(selected: false)) // 取消买齐项
          .updateLine('r-bread', (l) => l.copyWith(asNew: true, selected: true)) // 原项不在 → 明确作为新项
          .updateLine('r-oil', (l) => l.copyWith(substituteConfirmed: true, selected: true))
          .updateLine('r-extra', (l) => l.copyWith(selected: true));
      // r-yog 不勾不填。
      final writes = draft.selectedWrites();
      expect(writes, hasLength(3));
      expect(draft.previewHeader, '将添加到家庭共享购物清单：更新 0 项、新增 3 项');

      final result = await state.applyShoppingReuseWrites(
        ShoppingReuseBatch(baseFingerprint: draft.baseFingerprint, writes: writes),
      );
      expect(result.status, ShoppingReuseWriteStatus.done, reason: result.toString());
      expect(result.written, 3);

      expect(api.upserts, hasLength(3));
      expect(api.upserts.every((u) => u.$1 == 'shopping'), isTrue);
      const allowed = {'id', 'title', 'qty', 'added_by', 'is_done'};
      final byTitle = <String, Map<String, dynamic>>{};
      for (final (_, payload) in api.upserts) {
        expect(payload.keys.toSet(), allowed, reason: '新增只提交商品/规格/数量/添加人/未完成: $payload');
        expect(payload['is_done'], 0);
        expect(payload['added_by'], '我', reason: '添加人是当前成员，不是上次的负责人');
        for (final forbidden in const ['claimed_by', 'price', 'amount', 'receipt_id', 'txn_id', 'paid_cents', 'completed']) {
          expect(payload.containsKey(forbidden), isFalse, reason: '新增不应带 $forbidden');
        }
        byTitle[payload['title'] as String] = payload;
      }
      expect(byTitle.keys.toSet(), {'鸡蛋', '玉米油 4L', '纸巾'});
      expect(byTitle['鸡蛋']!['qty'], '10个');
      expect(byTitle['玉米油 4L']!['qty'], '2桶');
      expect(byTitle['纸巾']!['qty'], '1提');
      expect(byTitle.containsKey('花生油 5L'), isFalse, reason: '替代品新增的是实际购得的商品');
      expect(byTitle.containsKey('酸奶 200g'), isFalse, reason: '未勾选的 partial 不写');

      // 本地：未勾选项未被改动/新增；面包保留原认领。
      expect(state.shopping, hasLength(5));
      final bread2 = state.shopping.firstWhere((r) => r['id'] == 's-bread2');
      expect(bread2['qty'], '2个');
      expect(bread2['claimed_by'], 'id:dad');
      final yog = state.shopping.firstWhere((r) => r['id'] == 's-yog');
      expect(yog['qty'], '1盒');
      expect(yog['claimed_by'], 'id:mom');
      for (final id in ['new-2', 'new-3', 'new-4']) {
        final row = state.shopping.firstWhere((r) => r['id'] == id);
        expect(row.containsKey('claimed_by'), isFalse, reason: '新项不复制 claimed_by');
        expect(row.containsKey('price'), isFalse);
        expect(row.containsKey('receipt_id'), isFalse);
        expect(row['is_done'], 0);
        expect(row['added_by'], '我');
      }
      expect(state.shopping.firstWhere((r) => r['id'] == 'new-2')['title'], '鸡蛋');
      expect(state.shopping.firstWhere((r) => r['id'] == 'new-3')['title'], '玉米油 4L');
      expect(state.shopping.firstWhere((r) => r['id'] == 'new-4')['title'], '纸巾');
      // 服务端 store 只新增这 3 项，没有动原项。
      expect(api.store['shopping']!.keys.toSet(), {'new-2', 'new-3', 'new-4'});
      expect(api.store['shopping']!['new-3']!.containsKey('claimed_by'), isFalse);
      expect(state.outbox.entries.where((e) => e.resource == 'shopping'), isEmpty);
    });

    test('确认前家人中途添加：指纹变化 → stale 一项不写、不覆盖；刷新重算后再确认只写自己的项并保留原认领', () async {
      final api = _ReuseApi();
      final originalYog = _row('s-yog', '酸奶 200g', '1盒', claimedBy: 'id:mom');
      api.store['shopping'] = {'s-yog': Map<String, dynamic>.from(originalYog)};
      final state = _TestState(api)
        ..shopping = [Map<String, dynamic>.from(originalYog)];
      final run = _run([
        _ij('r-yog', '酸奶 200g', status: 'partial', qtyText: '3盒', shoppingItemId: 's-yog', planned: 3, purchased: 2, remaining: 1),
      ]);
      var draft = _draftOf(run, List<Map<String, dynamic>>.from(state.shopping));
      draft = draft.updateLine('r-yog', (l) => l.copyWith(totalInput: '3盒', selected: true));
      final batch = ShoppingReuseBatch(baseFingerprint: draft.baseFingerprint, writes: draft.selectedWrites());

      // 家人中途新增了一项。
      await state.addShoppingItem('鸡蛋', qty: '10个');
      expect(state.shopping.map((r) => r['title']).toSet(), {'酸奶 200g', '鸡蛋'});
      expect(state.shopping, hasLength(2));

      final stale = await state.applyShoppingReuseWrites(batch);
      expect(stale.status, ShoppingReuseWriteStatus.stale, reason: stale.toString());
      expect(stale.written, 0);
      expect(stale.message, '家庭购物清单已变化，请刷新预览后再确认');
      // 一项都没写：没有对 酸奶 的 upsert（家人的 鸡蛋 可能已被后台 flush，与本批无关）。
      expect(api.upserts.where((u) => u.$2['title'] == '酸奶 200g'), isEmpty);
      expect(api.upserts.where((u) => u.$2['id'] == 's-yog'), isEmpty);
      final yogRow = state.shopping.firstWhere((r) => r['id'] == 's-yog');
      expect(yogRow['qty'], '1盒', reason: '不能被静默覆盖');
      expect(yogRow['claimed_by'], 'id:mom');
      expect(state.shopping, hasLength(2), reason: '不能多出重复的酸奶项');
      expect(api.store['shopping']!['s-yog']!['qty'], '1盒', reason: '服务端原项也不能被写入');
      expect(api.store['shopping']!['s-yog']!['claimed_by'], 'id:mom');
      // 能算出差异供 UI 展示。
      final diff = shoppingListDiff(draft.familySnapshot, state.shopping);
      expect(diff, contains('新增「鸡蛋」'));

      // 重新预览：用当前清单重算草稿（新 id 前缀 old 不冲突），旧草稿的批次指纹已失效。
      final refreshed = _draftOf(run, List<Map<String, dynamic>>.from(state.shopping), prefix: 'r');
      expect(shoppingListFingerprint(state.shopping), refreshed.baseFingerprint);
      expect(refreshed.baseFingerprint, isNot(draft.baseFingerprint));
      final rLine = refreshed.lineById('r-yog')!;
      expect(rLine.originalState, ReuseOriginalState.active);
      expect(rLine.selected, isFalse);
      expect(rLine.totalInput, '');
      expect(refreshed.selectedWrites(), isEmpty, reason: '重新预览后需要用户重新确认');
      // 旧草稿即便硬提交也仍是 stale（指纹对不上）。
      final refreshedDraft = refreshed.updateLine('r-yog', (l) => l.copyWith(totalInput: '3盒', selected: true));
      final done = await state.applyShoppingReuseWrites(
        ShoppingReuseBatch(baseFingerprint: refreshedDraft.baseFingerprint, writes: refreshedDraft.selectedWrites()),
      );
      expect(done.status, ShoppingReuseWriteStatus.done, reason: done.toString());
      expect(done.written, 1);
      final after = state.shopping;
      expect(after, hasLength(2));
      final updated = after.firstWhere((r) => r['id'] == 's-yog');
      expect(updated['qty'], '3盒');
      expect(updated['claimed_by'], 'id:mom', reason: '更新不清理负责人');
      expect(after.any((r) => r['title'] == '鸡蛋'), isTrue, reason: '家人新增的项保留');
      expect(after.where((r) => r['title'] == '酸奶 200g'), hasLength(1));
      expect(api.upserts.where((u) => u.$2['id'] == 's-yog'), hasLength(1));
      final storedYog = api.store['shopping']!['s-yog']!;
      expect(storedYog['qty'], '3盒');
      expect(storedYog['claimed_by'], 'id:mom');
      expect(api.store['shopping']!.values.where((r) => r['title'] == '鸡蛋'), hasLength(1));
      expect(state.outbox.entries.where((e) => e.resource == 'shopping'), isEmpty);
    });

    test('4xx 失败：回滚本地、不假装已添加、草稿批次仍可重试；重试只写一次并保留原认领', () async {
      final api = _ReuseApi();
      final original = _row('s-milk', '牛奶 250ml', '1盒', claimedBy: 'id:mom', extra: {'price': 12.5, 'receipt_id': 'old-receipt'});
      api.store['shopping'] = {'s-milk': Map<String, dynamic>.from(original)};
      final state = _TestState(api)..shopping = [Map<String, dynamic>.from(original)];
      var calls = 0;
      api.onUpsert = (resource, row) async {
        calls++;
        if (calls == 1) {
          throw ApiException(400, 'invalid', code: 'invalid');
        }
        return api.mergeOk(resource, row);
      };
      final run = _run([
        _ij('r-milk', '牛奶 250ml', status: 'bought', qtyText: '2盒', shoppingItemId: 's-milk', planned: 2, purchased: 2),
      ]);
      final draft = _draftOf(run, List<Map<String, dynamic>>.from(state.shopping));
      final batch = ShoppingReuseBatch(baseFingerprint: draft.baseFingerprint, writes: draft.selectedWrites());
      expect(batch.writes, hasLength(1));

      final first = await state.applyShoppingReuseWrites(batch);
      expect(first.status, ShoppingReuseWriteStatus.failed, reason: first.toString());
      expect(first.isDone, isFalse);
      expect(first.written, 0);
      expect(first.remaining, 1);
      expect(first.message, '有 1 项写入失败，草稿已保留，可重试');
      // 本地回滚到提交前（数量/认领/其它字段都没变），也没有残留的 outbox 幽灵条目。
      expect(state.shopping, hasLength(1));
      expect(state.shopping.single['qty'], '1盒');
      expect(state.shopping.single['claimed_by'], 'id:mom');
      expect(state.shopping.single['price'], 12.5);
      expect(state.shopping.single['receipt_id'], 'old-receipt');
      expect(state.outbox.entries.where((e) => e.resource == 'shopping'), isEmpty);
      expect(api.store['shopping']!['s-milk']!['qty'], '1盒');
      expect(api.upserts, hasLength(1));

      // 草稿没被改动：仍勾选、仍就绪，可直接重试同一批。
      expect(draft.selectedWrites(), hasLength(1));
      expect(draft.lineById('r-milk')!.selected, isTrue);
      expect(draft.lineById('r-milk')!.plan.ready, isTrue);

      final second = await state.applyShoppingReuseWrites(batch);
      expect(second.status, ShoppingReuseWriteStatus.done, reason: second.toString());
      expect(second.written, 1);
      expect(state.shopping, hasLength(1), reason: '重试是更新原项，不重复新增');
      expect(state.shopping.single['qty'], '2盒');
      expect(state.shopping.single['claimed_by'], 'id:mom');
      expect(state.shopping.single['price'], 12.5);
      final stored = api.store['shopping']!['s-milk']!;
      expect(stored['qty'], '2盒');
      expect(stored['claimed_by'], 'id:mom');
      expect(stored['receipt_id'], 'old-receipt');
      expect(api.upserts, hasLength(2));
      expect(api.upserts.map((u) => u.$2['id']).toSet(), {'s-milk'});
      for (final (_, payload) in api.upserts) {
        expect(payload.keys.toSet(), {'id', 'title', 'qty'});
      }
      expect(state.outbox.entries.where((e) => e.resource == 'shopping'), isEmpty);
    });

    test('新增项 4xx 失败：回滚本地新增且清掉队列；重试复用同一 id 只新增一次', () async {
      final api = _ReuseApi();
      final state = _TestState(api)..shopping = [_row('s-yog', '酸奶 200g', '1盒', claimedBy: 'id:mom')];
      var calls = 0;
      api.onUpsert = (resource, row) async {
        calls++;
        if (calls == 1) throw ApiException(400, 'invalid', code: 'invalid');
        return api.mergeOk(resource, row);
      };
      final run = _run([
        _ij('r-extra', '纸巾', kind: 'extra', status: 'extra', qtyText: '1提', planned: 0, purchased: 1),
      ]);
      var draft = _draftOf(run, List<Map<String, dynamic>>.from(state.shopping));
      draft = draft.updateLine('r-extra', (l) => l.copyWith(selected: true));
      final batch = ShoppingReuseBatch(baseFingerprint: draft.baseFingerprint, writes: draft.selectedWrites());
      expect(batch.writes.single.id, 'new-1');

      final first = await state.applyShoppingReuseWrites(batch);
      expect(first.status, ShoppingReuseWriteStatus.failed);
      expect(first.message, contains('可重试'));
      expect(state.shopping.map((r) => r['title']).toList(), ['酸奶 200g'], reason: '失败时不能假装已添加');
      expect(state.outbox.entries.where((e) => e.resource == 'shopping'), isEmpty);
      expect(api.store['shopping']?.containsKey('new-1') ?? false, isFalse);

      // 重试前草稿 id 仍是 new-1；再提交成功。
      final second = await state.applyShoppingReuseWrites(batch);
      expect(second.status, ShoppingReuseWriteStatus.done, reason: second.toString());
      expect(second.written, 1);
      expect(state.shopping, hasLength(2));
      expect(state.shopping.where((r) => r['id'] == 'new-1'), hasLength(1));
      final added = state.shopping.firstWhere((r) => r['id'] == 'new-1');
      expect(added['title'], '纸巾');
      expect(added['qty'], '1提');
      expect(added['is_done'], 0);
      expect(added['added_by'], '我');
      expect(added.containsKey('claimed_by'), isFalse);
      expect(api.store['shopping']!.keys.toSet(), {'new-1'});
      expect(api.upserts, hasLength(2));
      expect(api.upserts.map((u) => u.$2['id']).toSet(), {'new-1'});
      expect(state.outbox.entries.where((e) => e.resource == 'shopping'), isEmpty);
    });

    test('离线失败：回滚、清掉本批队列；恢复在线后不会“提示失败却自动写入”，重试才成功', () async {
      final api = _ReuseApi();
      final original = _row('s-milk', '牛奶 250ml', '1盒', claimedBy: 'id:mom');
      api.store['shopping'] = {'s-milk': Map<String, dynamic>.from(original)};
      final state = _TestState(api, online: false)..shopping = [Map<String, dynamic>.from(original)];
      final run = _run([
        _ij('r-milk', '牛奶 250ml', status: 'bought', qtyText: '2盒', shoppingItemId: 's-milk', planned: 2, purchased: 2),
      ]);
      final draft = _draftOf(run, List<Map<String, dynamic>>.from(state.shopping));
      final batch = ShoppingReuseBatch(baseFingerprint: draft.baseFingerprint, writes: draft.selectedWrites());

      final first = await state.applyShoppingReuseWrites(batch);
      expect(first.status, ShoppingReuseWriteStatus.failed, reason: first.toString());
      expect(first.isDone, isFalse);
      expect(first.message, '有 1 项写入失败，草稿已保留，可重试');
      expect(api.upserts, isEmpty);
      expect(state.shopping.single['qty'], '1盒');
      expect(state.shopping.single['claimed_by'], 'id:mom');
      expect(state.outbox.entries.where((e) => e.resource == 'shopping'), isEmpty);

      // 恢复在线后后台 flush：没有幽灵写入。
      state.apiKey = 'test-key';
      await state.flushOutbox();
      expect(api.upserts, isEmpty, reason: '失败回滚的批次不能之后被自动补发');
      expect(state.shopping.single['qty'], '1盒');
      expect(api.store['shopping']!['s-milk']!['qty'], '1盒');

      // 用户手动重试 → 成功。
      final second = await state.applyShoppingReuseWrites(batch);
      expect(second.status, ShoppingReuseWriteStatus.done, reason: second.toString());
      expect(second.written, 1);
      expect(state.shopping.single['qty'], '2盒');
      expect(state.shopping.single['claimed_by'], 'id:mom');
      expect(api.upserts, hasLength(1));
      expect(api.store['shopping']!['s-milk']!['qty'], '2盒');
      expect(api.store['shopping']!['s-milk']!['claimed_by'], 'id:mom');
      expect(state.outbox.entries.where((e) => e.resource == 'shopping'), isEmpty);
    });

    test('并发重复提交/成功后再次提交：同批在途共享一次写入，只发一次；已完成批次再提交为 stale 不再写', () async {
      final api = _ReuseApi();
      final original = _row('s-milk', '牛奶 250ml', '1盒', claimedBy: 'id:mom');
      final state = _TestState(api)..shopping = [Map<String, dynamic>.from(original)];
      final run = _run([
        _ij('r-milk', '牛奶 250ml', status: 'bought', qtyText: '2盒', shoppingItemId: 's-milk', planned: 2, purchased: 2),
      ]);
      final draft = _draftOf(run, List<Map<String, dynamic>>.from(state.shopping));
      final batch = ShoppingReuseBatch(baseFingerprint: draft.baseFingerprint, writes: draft.selectedWrites());

      final gate = Completer<void>();
      api.hold = gate.future;
      final f1 = state.applyShoppingReuseWrites(batch);
      final f2 = state.applyShoppingReuseWrites(batch);
      await _waitFor(() => api.upserts.isNotEmpty, reason: '首个 upsert 发出');
      // 在途期间：只发了一次，本地只有一条乐观更新。
      expect(api.upserts, hasLength(1));
      expect(state.shopping, hasLength(1));
      expect(state.shopping.single['qty'], '2盒');

      gate.complete();
      final results = await Future.wait([f1, f2]);
      expect(results[0].status, ShoppingReuseWriteStatus.done, reason: results[0].toString());
      expect(results[1].status, ShoppingReuseWriteStatus.done, reason: results[1].toString());
      expect(results[0].written, 1);
      expect(results[1].written, 1);
      expect(api.upserts, hasLength(1), reason: '连点两次只发一次');
      expect(state.shopping, hasLength(1));
      expect(state.shopping.single['qty'], '2盒');
      expect(state.shopping.single['claimed_by'], 'id:mom');
      expect(api.store['shopping']!['s-milk']!['qty'], '2盒');
      expect(api.store['shopping']!.keys.toList(), ['s-milk']);
      expect(state.outbox.entries.where((e) => e.resource == 'shopping'), isEmpty);

      // 成功后（在途已清除）再用旧批次提交：指纹已变 → stale，不发第二次。
      api.hold = null;
      final again = await state.applyShoppingReuseWrites(batch);
      expect(again.status, ShoppingReuseWriteStatus.stale, reason: again.toString());
      expect(again.written, 0);
      expect(api.upserts, hasLength(1));
      expect(state.shopping.single['qty'], '2盒');
      expect(state.shopping, hasLength(1));
    });

    test('nothing：空写入批次不碰清单/网络；更新目标已完成或不存在时 stale 且回滚', () async {
      final api = _ReuseApi();
      final state = _TestState(api)..shopping = [_row('s-milk', '牛奶 250ml', '1盒', claimedBy: 'id:mom', isDone: 1)];
      final fp = shoppingListFingerprint(state.shopping);
      final nothing = await state.applyShoppingReuseWrites(
        const ShoppingReuseBatch(baseFingerprint: 'whatever', writes: []),
      );
      expect(nothing.status, ShoppingReuseWriteStatus.nothing);
      expect(api.upserts, isEmpty);

      // 预览时原项还待购，但确认前被家人勾成完成（指纹变化路径）。
      final staleByDone = await state.applyShoppingReuseWrites(
        ShoppingReuseBatch(
          baseFingerprint: fp,
          writes: const [
            ShoppingReuseWrite(kind: ShoppingReuseWriteKind.update, id: 's-milk', title: '牛奶 250ml', qty: '2盒'),
            ShoppingReuseWrite(kind: ShoppingReuseWriteKind.update, id: 's-gone', title: '面包', qty: '1袋'),
          ],
        ),
      );
      expect(staleByDone.status, ShoppingReuseWriteStatus.stale, reason: staleByDone.toString());
      expect(staleByDone.written, 0);
      expect(api.upserts, isEmpty);
      expect(state.shopping, hasLength(1));
      expect(state.shopping.single['qty'], '1盒');
      expect(state.outbox.entries.where((e) => e.resource == 'shopping'), isEmpty);
    });
  });

  // =========================================================================
  // D. Widget：家庭购物页入口 + 草稿 sheet
  // =========================================================================
  group('家庭购物页「照上次买」入口', () {
    testWidgets('无最近记录（run=null）：不显示入口，手工添购物 FAB 仍在，无失败提示，不假装有草稿', (tester) async {
      final api = _ReuseApi();
      final state = _TestState(api);
      final repo = _FakeReuseRepository(state, run: null);
      await _pumpHub(tester, state, repo);
      expect(repo.fetchCount, 1);
      expect(repo.actualsCount, 0);
      expect(find.byKey(const ValueKey('family-hub-reuse-entry')), findsNothing);
      expect(find.byKey(const ValueKey('family-hub-reuse-open')), findsNothing);
      expect(find.byKey(const ValueKey('family-hub-reuse-hint')), findsNothing);
      expect(find.text('照上次买'), findsNothing);
      expect(find.byKey(const ValueKey('family-hub-fab')), findsOneWidget);
      expect(find.text('添购物'), findsWidgets);
      expect(api.upserts, isEmpty);
      expect(api.requested, isEmpty);

      // 手工入口仍然可用：点 FAB 打开添购物对话框。
      await tester.tap(find.byKey(const ValueKey('family-hub-fab')));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsOneWidget);
      await tester.tapAt(const Offset(4, 4));
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);
    });

    testWidgets('读取最近记录失败：轻提示 + 手工入口保留，不显示入口、不产生草稿', (tester) async {
      final api = _ReuseApi();
      final state = _TestState(api);
      final repo = _FakeReuseRepository(state, error: ApiException(500, 'boom'));
      await _pumpHub(tester, state, repo);
      expect(find.byKey(const ValueKey('family-hub-reuse-entry')), findsNothing);
      expect(find.byKey(const ValueKey('family-hub-reuse-open')), findsNothing);
      expect(find.text('照上次买'), findsNothing);
      expect(find.byKey(const ValueKey('family-hub-reuse-hint')), findsOneWidget);
      expect(find.text('上次采购记录暂时没取到，可手工添加'), findsOneWidget);
      expect(find.byKey(const ValueKey('family-hub-fab')), findsOneWidget);
      expect(find.text('添购物'), findsWidgets);
      expect(api.upserts, isEmpty);
    });

    testWidgets('入口可关闭/恢复：关闭偏好只写本机非敏感布尔值，不写家庭数据；重进页面保持关闭，恢复后移除本机键', (tester) async {
      final api = _ReuseApi();
      final state = _TestState(api)
        ..shopping = [_row('s-yog', '酸奶 200g', '1盒', claimedBy: 'id:mom')];
      final run = _run([
        _ij('r-extra', '纸巾', kind: 'extra', status: 'extra', qtyText: '1提'),
      ]);
      final repo = _FakeReuseRepository(state, run: run);
      await _pumpHub(tester, state, repo);
      expect(repo.fetchCount, 1);
      expect(find.byKey(const ValueKey('family-hub-reuse-entry')), findsOneWidget);
      expect(find.text('照上次买'), findsOneWidget);
      expect(find.text('按上次「周末采购」列草稿，确认后才写入共享清单'), findsOneWidget);
      expect(find.byKey(const ValueKey('family-hub-reuse-open')), findsOneWidget);
      expect(find.byKey(const ValueKey('family-hub-reuse-restore')), findsNothing);
      // 原有手工添购物入口未被挤掉。
      expect(find.byKey(const ValueKey('family-hub-fab')), findsOneWidget);
      expect(find.text('酸奶 200g × 1盒'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('family-hub-reuse-hide')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('family-hub-reuse-entry')), findsNothing);
      expect(find.byKey(const ValueKey('family-hub-reuse-open')), findsNothing);
      expect(find.text('照上次买'), findsNothing);
      expect(find.byKey(const ValueKey('family-hub-reuse-restore')), findsOneWidget);
      expect(find.byKey(const ValueKey('family-hub-fab')), findsOneWidget);

      const scope = 'http://127.0.0.1:9#me';
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys().toSet(), {purchaseReuseEntryPrefsKey(scope)});
      expect(prefs.getBool(purchaseReuseEntryPrefsKey(scope)), isTrue);
      // 纯本机 UI 偏好：不触网、不写清单、不写 outbox。
      expect(api.upserts, isEmpty);
      expect(api.requested, isEmpty);
      expect(state.shopping, hasLength(1));
      expect(state.shopping.single['qty'], '1盒');
      expect(state.outbox.entries, isEmpty);

      // 重新进入页面（同一份本机偏好）→ 仍保持收起。
      await tester.pumpWidget(MaterialApp(
        home: FamilyHubPage(
          key: const ValueKey('hub-again'),
          state: state,
          reuseRepository: repo,
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('family-hub-reuse-entry')), findsNothing);
      expect(find.byKey(const ValueKey('family-hub-reuse-open')), findsNothing);
      expect(find.byKey(const ValueKey('family-hub-reuse-restore')), findsOneWidget);

      // 恢复入口：只移除本机偏好键，不写家庭数据。
      await tester.tap(find.byKey(const ValueKey('family-hub-reuse-restore')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('family-hub-reuse-entry')), findsOneWidget);
      expect(find.byKey(const ValueKey('family-hub-reuse-open')), findsOneWidget);
      expect(find.byKey(const ValueKey('family-hub-reuse-restore')), findsNothing);
      expect(prefs.getKeys(), isEmpty);
      expect(api.upserts, isEmpty);
      expect(api.requested, isEmpty);
      expect(state.shopping, hasLength(1));
    });
  });

  group('「照上次买」草稿 sheet', () {
    testWidgets('partial 3/2/1：显示计划/实购/替代/剩余与“已有 1 盒 待购”；不填总量不能勾；填 1 盒无需补差；填 3 盒才补差额 2 盒且不自动勾；取消零写入', (tester) async {
      final api = _ReuseApi();
      final state = _TestState(api)
        ..shopping = [
          _row('s-yog', '酸奶 200g', '1盒', claimedBy: 'id:mom', extra: {'price': 12.5, 'receipt_id': 'old-receipt'}),
        ];
      final run = _run([
        _ij('r-yog', '酸奶 200g', status: 'partial', qtyText: '3盒', shoppingItemId: 's-yog', planned: 3, purchased: 2, remaining: 1),
      ]);
      final repo = _FakeReuseRepository(state, run: run);
      await _pumpHub(tester, state, repo);
      await tester.tap(find.byKey(const ValueKey('family-hub-reuse-open')));
      await tester.pumpAndSettle();

      expect(find.text('本地草稿 · 上次：周末采购'), findsOneWidget);
      expect(find.textContaining('只复用商品、规格和数量，不带入金额、凭证或负责人'), findsOneWidget);
      // 计划量 / 上次实购量 / 替代量 / 剩余量 分开显示。
      expect(find.text('计划 3 盒'), findsOneWidget);
      expect(find.text('实购 2 盒'), findsOneWidget);
      expect(find.text('替代 —'), findsOneWidget);
      expect(find.text('剩余 1 盒'), findsOneWidget);
      expect(find.text('部分买到'), findsOneWidget);
      // 已有 1 盒待购：不能只按 remaining=1 来买。
      expect(find.text('已有 1 盒 待购（不要只按剩余量买）'), findsOneWidget);
      expect(find.text('清单已有 1 盒 待购；请填写本次待购总量（如 3盒），才会补差额'), findsOneWidget);
      expect(find.byKey(const ValueKey('purchase-reuse-total-r-yog')), findsOneWidget);

      expect(_reuseCheckbox(tester, 'purchase-reuse-check-r-yog').value, isFalse);
      expect(_reuseCheckbox(tester, 'purchase-reuse-check-r-yog').onChanged, isNull, reason: '没填总量不能勾选');
      expect(_reuseConfirmButton(tester).onPressed, isNull);
      expect(_reuseHeaderText(tester), '尚未勾选要复用的商品');

      // 明确把本次待购总量设为 1 盒 → 已有 1 盒，无需补差，仍不可勾。
      await tester.enterText(find.byKey(const ValueKey('purchase-reuse-total-r-yog')), '1盒');
      await tester.pump();
      expect(find.text('清单已有 1 盒 待购，无需补差额'), findsOneWidget);
      expect(_reuseCheckbox(tester, 'purchase-reuse-check-r-yog').onChanged, isNull);
      expect(_reuseConfirmButton(tester).onPressed, isNull);

      // 明确设为 3 盒 → 补差额 2 盒、更新为 3 盒；可勾但不会自动勾。
      await tester.enterText(find.byKey(const ValueKey('purchase-reuse-total-r-yog')), '3盒');
      await tester.pump();
      expect(find.text('已有 1 盒 待购，补差额 2 盒，更新为 3 盒（保留现有认领）'), findsOneWidget);
      expect(_reuseCheckbox(tester, 'purchase-reuse-check-r-yog').onChanged, isNotNull);
      expect(_reuseCheckbox(tester, 'purchase-reuse-check-r-yog').value, isFalse);
      expect(_reuseHeaderText(tester), '尚未勾选要复用的商品');
      expect(_reuseConfirmButton(tester).onPressed, isNull);

      await tester.tap(find.byKey(const ValueKey('purchase-reuse-check-r-yog')));
      await tester.pump();
      expect(_reuseHeaderText(tester), '将添加到家庭共享购物清单：更新 1 项、新增 0 项');
      expect(find.text('• 更新「酸奶 200g」：数量 1盒 → 3盒（保留当前认领）'), findsOneWidget);
      expect(_reuseConfirmButton(tester).onPressed, isNotNull);
      expect(
        find.descendant(of: find.byKey(const ValueKey('purchase-reuse-confirm')), matching: find.text('确认写入（1）')),
        findsOneWidget,
      );

      // 取消 → sheet 关闭，零写入、零请求、清单原样。
      await tester.tap(find.byKey(const ValueKey('purchase-reuse-cancel')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('purchase-reuse-confirm')), findsNothing);
      expect(find.byKey(const ValueKey('purchase-reuse-preview-header')), findsNothing);
      expect(api.upserts, isEmpty);
      expect(api.requested, isEmpty);
      expect(state.shopping, hasLength(1));
      expect(state.shopping.single['qty'], '1盒');
      expect(state.shopping.single['claimed_by'], 'id:mom');
      expect(state.shopping.single['price'], 12.5);
      expect(state.shopping.single['receipt_id'], 'old-receipt');
      expect(state.outbox.entries.where((e) => e.resource == 'shopping'), isEmpty);
      expect(find.text('酸奶 200g × 1盒'), findsOneWidget);
    });

    testWidgets('确认 partial：只写 1 项，更新原项为 3 盒并保留原认领/金额/凭证，不新增不写完成状态', (tester) async {
      final api = _ReuseApi();
      final original = _row('s-yog', '酸奶 200g', '1盒', claimedBy: 'id:mom', extra: {'price': 12.5, 'receipt_id': 'old-receipt', 'txn_id': 'old-txn'});
      api.store['shopping'] = {'s-yog': Map<String, dynamic>.from(original)};
      final state = _TestState(api)..shopping = [Map<String, dynamic>.from(original)];
      final run = _run([
        _ij('r-yog', '酸奶 200g', status: 'partial', qtyText: '3盒', shoppingItemId: 's-yog', planned: 3, purchased: 2, remaining: 1),
        _ij('r-bread', '面包', status: 'bought', qtyText: '2个', shoppingItemId: 's-bread', planned: 2, purchased: 2),
      ]);
      final repo = _FakeReuseRepository(state, run: run);
      await _pumpHub(tester, state, repo);
      await tester.tap(find.byKey(const ValueKey('family-hub-reuse-open')));
      await tester.pumpAndSettle();
      // 原项不在的面包（bought）默认不选、要“作为新项添加”；不应被写。
      expect(_reuseCheckbox(tester, 'purchase-reuse-check-r-bread').onChanged, isNull);
      expect(find.byKey(const ValueKey('purchase-reuse-as-new-r-bread')), findsOneWidget);

      await tester.enterText(find.byKey(const ValueKey('purchase-reuse-total-r-yog')), '3盒');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('purchase-reuse-check-r-yog')));
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('purchase-reuse-confirm')));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('purchase-reuse-confirm')), findsNothing, reason: '成功后关闭 sheet');
      expect(find.text('已写入家庭共享购物清单 1 项'), findsOneWidget);
      expect(api.requested, isEmpty);
      expect(api.upserts, hasLength(1));
      final (resource, payload) = api.upserts.single;
      expect(resource, 'shopping');
      expect(payload.keys.toSet(), {'id', 'title', 'qty'});
      expect(payload['id'], 's-yog');
      expect(payload['title'], '酸奶 200g');
      expect(payload['qty'], '3盒');
      for (final forbidden in const ['claimed_by', 'is_done', 'price', 'amount', 'receipt_id', 'txn_id', 'paid_cents', 'completed']) {
        expect(payload.containsKey(forbidden), isFalse, reason: '不应发送 $forbidden');
      }
      expect(state.shopping, hasLength(1), reason: '未勾选的买齐项不新增');
      final row = state.shopping.single;
      expect(row['qty'], '3盒');
      expect(row['claimed_by'], 'id:mom');
      expect(row['price'], 12.5);
      expect(row['receipt_id'], 'old-receipt');
      expect(row['txn_id'], 'old-txn');
      expect(row['is_done'], 0);
      final stored = api.store['shopping']!['s-yog']!;
      expect(stored['qty'], '3盒');
      expect(stored['claimed_by'], 'id:mom');
      expect(stored['price'], 12.5);
      expect(stored['receipt_id'], 'old-receipt');
      expect(api.store['shopping']!.keys.toSet(), {'s-yog'});
      expect(state.outbox.entries.where((e) => e.resource == 'shopping'), isEmpty);
      // 页面清单已更新，没有出现面包。
      expect(find.text('酸奶 200g × 3盒'), findsOneWidget);
      expect(find.textContaining('面包'), findsNothing);

      // 等 SnackBar 自动消失，避免遗留计时器。
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('替代品：显示上次计划与实际购得，默认不选且未确认不能勾；确认后也不自动勾；extra 默认不选、勾选才新增；确认只写勾选的替代品+加购', (tester) async {
      final api = _ReuseApi();
      final state = _TestState(api)..shopping = [_row('s-rice', '大米 5kg', '1袋', claimedBy: 'id:dad')];
      final run = _run([
        _ij('r-oil', '花生油 5L', status: 'substitute', qtyText: '1桶', shoppingItemId: 's-oil', planned: 1, substitute: 1),
        _ij('r-tissue', '纸巾', kind: 'extra', status: 'extra', qtyText: '1提', planned: 0, purchased: 1),
      ]);
      final repo = _FakeReuseRepository(state, run: run, actuals: {'r-oil': _subActual});
      await _pumpHub(tester, state, repo);
      await tester.tap(find.byKey(const ValueKey('family-hub-reuse-open')));
      await tester.pumpAndSettle();

      expect(find.text('替代品'), findsOneWidget);
      expect(find.text('临时加购'), findsOneWidget);
      expect(find.text('上次计划：花生油 5L × 1桶'), findsOneWidget);
      expect(find.text('实际购得：玉米油 4L × 2桶'), findsOneWidget);
      expect(find.text('上次额外买的，默认不选；需要的话再勾选加入清单。'), findsOneWidget);

      // 替代品：未确认 → 勾选禁用、默认不选。
      expect(_reuseCheckbox(tester, 'purchase-reuse-check-r-oil').value, isFalse);
      expect(_reuseCheckbox(tester, 'purchase-reuse-check-r-oil').onChanged, isNull);
      expect(_reuseCheckbox(tester, 'purchase-reuse-substitute-confirm-r-oil').value, isFalse);
      expect(_reuseCheckbox(tester, 'purchase-reuse-substitute-confirm-r-oil').onChanged, isNotNull);
      // extra：可勾但默认不选。
      expect(_reuseCheckbox(tester, 'purchase-reuse-check-r-tissue').value, isFalse);
      expect(_reuseCheckbox(tester, 'purchase-reuse-check-r-tissue').onChanged, isNotNull);
      expect(_reuseHeaderText(tester), '尚未勾选要复用的商品');
      expect(_reuseConfirmButton(tester).onPressed, isNull);

      // 未确认就尝试点替代品勾选框：不产生选中、不产生预览。
      await tester.tap(find.byKey(const ValueKey('purchase-reuse-check-r-oil')), warnIfMissed: false);
      await tester.pump();
      expect(_reuseCheckbox(tester, 'purchase-reuse-check-r-oil').value, isFalse);
      expect(_reuseHeaderText(tester), '尚未勾选要复用的商品');

      // 勾 extra → 只预览新增“纸巾”。
      await tester.tap(find.byKey(const ValueKey('purchase-reuse-check-r-tissue')));
      await tester.pump();
      expect(_reuseHeaderText(tester), '将添加到家庭共享购物清单：更新 0 项、新增 1 项');
      expect(find.text('• 新增「纸巾」× 1提'), findsOneWidget);

      // 确认替代品规格 → 可勾但仍未自动勾选/未计入预览。
      await tester.tap(find.byKey(const ValueKey('purchase-reuse-substitute-confirm-r-oil')));
      await tester.pump();
      expect(_reuseCheckbox(tester, 'purchase-reuse-substitute-confirm-r-oil').value, isTrue);
      expect(_reuseCheckbox(tester, 'purchase-reuse-check-r-oil').onChanged, isNotNull);
      expect(_reuseCheckbox(tester, 'purchase-reuse-check-r-oil').value, isFalse);
      expect(_reuseHeaderText(tester), '将添加到家庭共享购物清单：更新 0 项、新增 1 项');
      expect(find.textContaining('花生油'), findsOneWidget, reason: '只在“上次计划”一行里出现，不会作为新增项');

      // 勾选替代品 → 新增实际购得的 玉米油 4L × 2桶。
      await tester.tap(find.byKey(const ValueKey('purchase-reuse-check-r-oil')));
      await tester.pump();
      expect(_reuseHeaderText(tester), '将添加到家庭共享购物清单：更新 0 项、新增 2 项');
      expect(find.text('• 新增「玉米油 4L」× 2桶'), findsOneWidget);
      expect(find.text('• 新增「纸巾」× 1提'), findsOneWidget);
      expect(find.textContaining('新增「花生油'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('purchase-reuse-confirm')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('purchase-reuse-confirm')), findsNothing);
      expect(find.text('已写入家庭共享购物清单 2 项'), findsOneWidget);

      expect(api.upserts, hasLength(2));
      final byTitle = <String, Map<String, dynamic>>{};
      for (final (resource, payload) in api.upserts) {
        expect(resource, 'shopping');
        expect(payload.keys.toSet(), {'id', 'title', 'qty', 'added_by', 'is_done'});
        expect(payload['added_by'], '我');
        expect(payload['is_done'], 0);
        for (final forbidden in const ['claimed_by', 'price', 'amount', 'receipt_id', 'txn_id', 'paid_cents', 'completed']) {
          expect(payload.containsKey(forbidden), isFalse, reason: '不应发送 $forbidden');
        }
        byTitle[payload['title'] as String] = payload;
      }
      expect(byTitle.keys.toSet(), {'玉米油 4L', '纸巾'});
      expect(byTitle['玉米油 4L']!['qty'], '2桶');
      expect(byTitle['纸巾']!['qty'], '1提');
      expect(byTitle.containsKey('花生油 5L'), isFalse);

      final titles = state.shopping.map((r) => r['title']).toList();
      expect(titles, hasLength(3));
      expect(titles.toSet(), {'大米 5kg', '玉米油 4L', '纸巾'});
      // 原有大米项完全没动。
      final rice = state.shopping.firstWhere((r) => r['id'] == 's-rice');
      expect(rice['qty'], '1袋');
      expect(rice['claimed_by'], 'id:dad');
      for (final row in state.shopping.where((r) => r['title'] != '大米 5kg')) {
        expect(row.containsKey('claimed_by'), isFalse, reason: '新项不复制负责人/认领');
        expect(row.containsKey('price'), isFalse);
        expect(row.containsKey('receipt_id'), isFalse);
        expect(row['is_done'], 0);
        expect(row['added_by'], '我');
      }
      // 页面内草稿用默认 UUID 生成新项 id：服务端只多了这 2 项，原大米项没被写。
      expect(api.store['shopping'], hasLength(2));
      expect(api.store['shopping']!.keys, isNot(contains('s-rice')));
      expect(api.store['shopping']!.keys.toSet(), state.shopping.where((r) => r['title'] != '大米 5kg').map((r) => r['id']).toSet());
      expect(state.outbox.entries.where((e) => e.resource == 'shopping'), isEmpty);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('未取到替代品实际明细：显示“未读取到…请手工添加”，确认框与勾选框均禁用，不产生写入', (tester) async {
      final api = _ReuseApi();
      final state = _TestState(api)..shopping = [_row('s-rice', '大米 5kg', '1袋')];
      final run = _run([
        _ij('r-oil', '花生油 5L', status: 'substitute', qtyText: '1桶', shoppingItemId: 's-oil', planned: 1, substitute: 1),
      ]);
      final repo = _FakeReuseRepository(state, run: run, actuals: const {});
      await _pumpHub(tester, state, repo);
      await tester.tap(find.byKey(const ValueKey('family-hub-reuse-open')));
      await tester.pumpAndSettle();
      expect(find.text('实际购得：未读取到替代品明细，请手工添加'), findsOneWidget);
      expect(_reuseCheckbox(tester, 'purchase-reuse-substitute-confirm-r-oil').onChanged, isNull);
      expect(_reuseCheckbox(tester, 'purchase-reuse-check-r-oil').onChanged, isNull);
      expect(find.text('未能读取上次实际购得的替代品名称/数量，请手工添加'), findsOneWidget);
      expect(_reuseConfirmButton(tester).onPressed, isNull);
      expect(_reuseHeaderText(tester), '尚未勾选要复用的商品');
      await tester.tap(find.byKey(const ValueKey('purchase-reuse-cancel')));
      await tester.pumpAndSettle();
      expect(api.upserts, isEmpty);
      expect(state.shopping, hasLength(1));
    });

    testWidgets('写入失败：保留草稿（仍勾选、仍可写）、显示错误可重试；重试成功才关闭并提示，只发一次成功写入', (tester) async {
      final api = _ReuseApi();
      final original = _row('s-milk', '牛奶 250ml', '1盒', claimedBy: 'id:mom', extra: {'price': 12.5, 'receipt_id': 'old-receipt'});
      api.store['shopping'] = {'s-milk': Map<String, dynamic>.from(original)};
      final state = _TestState(api)..shopping = [Map<String, dynamic>.from(original)];
      var calls = 0;
      api.onUpsert = (resource, row) async {
        calls++;
        if (calls == 1) throw ApiException(400, 'invalid', code: 'invalid');
        return api.mergeOk(resource, row);
      };
      final run = _run([
        _ij('r-milk', '牛奶 250ml', status: 'bought', qtyText: '2盒', shoppingItemId: 's-milk', planned: 2, purchased: 2),
      ]);
      final repo = _FakeReuseRepository(state, run: run);
      await _pumpHub(tester, state, repo);
      await tester.tap(find.byKey(const ValueKey('family-hub-reuse-open')));
      await tester.pumpAndSettle();

      // 买齐项且原项仍待购 → 默认勾选、默认就绪。
      expect(_reuseCheckbox(tester, 'purchase-reuse-check-r-milk').value, isTrue);
      expect(_reuseHeaderText(tester), '将添加到家庭共享购物清单：更新 1 项、新增 0 项');
      expect(find.text('• 更新「牛奶 250ml」：数量 1盒 → 2盒（保留当前认领）'), findsOneWidget);
      expect(_reuseConfirmButton(tester).onPressed, isNotNull);
      expect(find.descendant(of: find.byKey(const ValueKey('purchase-reuse-confirm')), matching: find.text('确认写入（1）')), findsOneWidget);

      // 第一次确认 → 4xx：sheet 不关闭、草稿保留、显示错误；清单/服务端未变、无残留队列。
      await tester.tap(find.byKey(const ValueKey('purchase-reuse-confirm')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('purchase-reuse-confirm')), findsOneWidget, reason: '失败时不关闭 sheet');
      expect(find.byKey(const ValueKey('purchase-reuse-error')), findsOneWidget);
      expect(find.textContaining('有 1 项写入失败，草稿已保留，可重试'), findsOneWidget);
      expect(find.textContaining('（未写入的项目仍在草稿中）'), findsOneWidget);
      expect(api.upserts, hasLength(1));
      expect(find.text('确认写入（1）'), findsOneWidget);
      expect(_reuseCheckbox(tester, 'purchase-reuse-check-r-milk').value, isTrue, reason: '失败后草稿仍勾选');
      expect(_reuseConfirmButton(tester).onPressed, isNotNull);
      expect(_reuseHeaderText(tester), '将添加到家庭共享购物清单：更新 1 项、新增 0 项');
      expect(state.shopping, hasLength(1));
      expect(state.shopping.single['qty'], '1盒', reason: '失败不能假装已添加/已更新');
      expect(state.shopping.single['claimed_by'], 'id:mom');
      expect(api.store['shopping']!['s-milk']!['qty'], '1盒');
      expect(state.outbox.entries.where((e) => e.resource == 'shopping'), isEmpty);
      expect(find.text('已写入家庭共享购物清单 1 项'), findsNothing);
      // 主页面也没出现更新后的数量。
      expect(find.text('牛奶 250ml × 2盒'), findsNothing);

      // 直接重试（同一草稿、同一批次）→ 成功。
      await tester.tap(find.byKey(const ValueKey('purchase-reuse-confirm')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('purchase-reuse-confirm')), findsNothing);
      expect(find.text('已写入家庭共享购物清单 1 项'), findsOneWidget);
      expect(api.upserts, hasLength(2));
      expect(api.upserts.map((u) => u.$2['id']).toSet(), {'s-milk'});
      expect(state.shopping, hasLength(1));
      expect(state.shopping.single['qty'], '2盒');
      expect(state.shopping.single['claimed_by'], 'id:mom');
      expect(state.shopping.single['price'], 12.5);
      expect(state.shopping.single['receipt_id'], 'old-receipt');
      expect(api.store['shopping']!['s-milk']!['qty'], '2盒');
      expect(api.store['shopping']!['s-milk']!['claimed_by'], 'id:mom');
      expect(api.store['shopping']!.keys.toSet(), {'s-milk'});
      expect(state.outbox.entries.where((e) => e.resource == 'shopping'), isEmpty);
      expect(find.text('牛奶 250ml × 2盒'), findsOneWidget);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('连点防重：保存中按钮禁用并显示进度，重复点击不会再发请求；只写入一次', (tester) async {
      final api = _ReuseApi();
      final original = _row('s-milk', '牛奶 250ml', '1盒', claimedBy: 'id:mom');
      api.store['shopping'] = {'s-milk': Map<String, dynamic>.from(original)};
      final state = _TestState(api)..shopping = [Map<String, dynamic>.from(original)];
      final run = _run([
        _ij('r-milk', '牛奶 250ml', status: 'bought', qtyText: '2盒', shoppingItemId: 's-milk', planned: 2, purchased: 2),
      ]);
      final repo = _FakeReuseRepository(state, run: run);
      await _pumpHub(tester, state, repo);
      await tester.tap(find.byKey(const ValueKey('family-hub-reuse-open')));
      await tester.pumpAndSettle();

      final gate = Completer<void>();
      api.hold = gate.future;
      await tester.tap(find.byKey(const ValueKey('purchase-reuse-confirm')));
      await tester.pump();
      // 在途：确认按钮禁用并显示进度；取消/关闭也不可用。
      expect(_reuseConfirmButton(tester).onPressed, isNull);
      expect(
        find.descendant(of: find.byKey(const ValueKey('purchase-reuse-confirm')), matching: find.byType(CircularProgressIndicator)),
        findsOneWidget,
      );
      expect(tester.widget<OutlinedButton>(find.byKey(const ValueKey('purchase-reuse-cancel'))).onPressed, isNull);
      expect(tester.widget<IconButton>(find.byKey(const ValueKey('purchase-reuse-close'))).onPressed, isNull);

      // 连续再点两次确认 → 无效，不会多写。
      await tester.tap(find.byKey(const ValueKey('purchase-reuse-confirm')), warnIfMissed: false);
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('purchase-reuse-confirm')), warnIfMissed: false);
      await tester.pump();

      gate.complete();
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('purchase-reuse-confirm')), findsNothing);
      expect(find.text('已写入家庭共享购物清单 1 项'), findsOneWidget);
      expect(api.upserts, hasLength(1), reason: '重复点击只产生一次写入请求');
      expect(state.shopping, hasLength(1));
      expect(state.shopping.single['qty'], '2盒');
      expect(state.shopping.single['claimed_by'], 'id:mom');
      expect(api.store['shopping']!['s-milk']!['qty'], '2盒');
      expect(api.store['shopping']!.keys.toList(), ['s-milk']);
      expect(state.outbox.entries.where((e) => e.resource == 'shopping'), isEmpty);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('确认前家人中途添加：实时提示差异、禁用确认不静默覆盖；“重新预览”后需重新填写/勾选，再确认只写自己的项并保留原认领', (tester) async {
      final api = _ReuseApi();
      final original = _row('s-yog', '酸奶 200g', '1盒', claimedBy: 'id:mom');
      api.store['shopping'] = {'s-yog': Map<String, dynamic>.from(original)};
      final state = _TestState(api)..shopping = [Map<String, dynamic>.from(original)];
      final run = _run([
        _ij('r-yog', '酸奶 200g', status: 'partial', qtyText: '3盒', shoppingItemId: 's-yog', planned: 3, purchased: 2, remaining: 1),
      ]);
      final repo = _FakeReuseRepository(state, run: run);
      await _pumpHub(tester, state, repo);
      await tester.tap(find.byKey(const ValueKey('family-hub-reuse-open')));
      await tester.pumpAndSettle();

      await tester.enterText(find.byKey(const ValueKey('purchase-reuse-total-r-yog')), '3盒');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('purchase-reuse-check-r-yog')));
      await tester.pump();
      expect(_reuseHeaderText(tester), '将添加到家庭共享购物清单：更新 1 项、新增 0 项');
      expect(_reuseConfirmButton(tester).onPressed, isNotNull);
      expect(find.byKey(const ValueKey('purchase-reuse-stale-banner')), findsNothing);

      // 家人在此期间新增了“鸡蛋”。
      await state.addShoppingItem('鸡蛋', qty: '10个');
      await tester.pumpAndSettle();
      expect(state.shopping.map((r) => r['title']).toSet(), {'酸奶 200g', '鸡蛋'});
      expect(find.byKey(const ValueKey('purchase-reuse-stale-banner')), findsOneWidget);
      expect(find.textContaining('家庭共享购物清单已变化：新增「鸡蛋」'), findsOneWidget);
      expect(find.byKey(const ValueKey('purchase-reuse-refresh')), findsOneWidget);
      // 确认按钮被禁用：不能静默覆盖家人改动。
      expect(_reuseConfirmButton(tester).onPressed, isNull);
      await tester.tap(find.byKey(const ValueKey('purchase-reuse-confirm')), warnIfMissed: false);
      await tester.pumpAndSettle();
      // 还没写入酸奶；原项保持 1 盒/原认领，鸡蛋保留。
      expect(api.upserts.where((u) => u.$2['id'] == 's-yog'), isEmpty);
      expect(api.upserts.where((u) => u.$2['title'] == '酸奶 200g'), isEmpty);
      final before = state.shopping.firstWhere((r) => r['id'] == 's-yog');
      expect(before['qty'], '1盒');
      expect(before['claimed_by'], 'id:mom');
      expect(state.shopping.where((r) => r['title'] == '酸奶 200g'), hasLength(1));
      expect(state.shopping.where((r) => r['title'] == '鸡蛋'), hasLength(1));
      expect(api.store['shopping']!['s-yog']!['qty'], '1盒');
      expect(find.byKey(const ValueKey('purchase-reuse-confirm')), findsOneWidget, reason: '未写入时 sheet 不关闭');

      // 重新预览：按最新清单重算草稿；差异提示消失，旧输入/勾选清空，需用户重新确认。
      await tester.tap(find.byKey(const ValueKey('purchase-reuse-refresh')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('purchase-reuse-stale-banner')), findsNothing);
      expect(find.text('清单已有 1 盒 待购；请填写本次待购总量（如 3盒），才会补差额'), findsOneWidget);
      final refreshedTotal = tester.widget<TextField>(find.byKey(const ValueKey('purchase-reuse-total-r-yog')));
      expect(refreshedTotal.controller!.text, isEmpty, reason: '重新预览清空旧的总量输入');
      expect(_reuseCheckbox(tester, 'purchase-reuse-check-r-yog').value, isFalse);
      expect(_reuseCheckbox(tester, 'purchase-reuse-check-r-yog').onChanged, isNull);
      expect(_reuseHeaderText(tester), '尚未勾选要复用的商品');
      expect(_reuseConfirmButton(tester).onPressed, isNull);

      // 重新填写/勾选/确认 → 只写酸奶，保留原认领与家人的鸡蛋。
      await tester.enterText(find.byKey(const ValueKey('purchase-reuse-total-r-yog')), '3盒');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('purchase-reuse-check-r-yog')));
      await tester.pump();
      expect(_reuseConfirmButton(tester).onPressed, isNotNull);
      await tester.tap(find.byKey(const ValueKey('purchase-reuse-confirm')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('purchase-reuse-confirm')), findsNothing);
      expect(find.text('已写入家庭共享购物清单 1 项'), findsOneWidget);

      final after = state.shopping;
      expect(after, hasLength(2));
      final yog = after.firstWhere((r) => r['id'] == 's-yog');
      expect(yog['qty'], '3盒');
      expect(yog['claimed_by'], 'id:mom', reason: '更新不清掉原负责人');
      expect(after.where((r) => r['title'] == '酸奶 200g'), hasLength(1));
      final egg = after.singleWhere((r) => r['title'] == '鸡蛋');
      expect(egg['qty'], '10个');
      expect(api.upserts.where((u) => u.$2['id'] == 's-yog'), hasLength(1));
      final storedYog = api.store['shopping']!['s-yog']!;
      expect(storedYog['qty'], '3盒');
      expect(storedYog['claimed_by'], 'id:mom');
      expect(api.store['shopping']!.values.where((r) => r['title'] == '鸡蛋'), hasLength(1));
      expect(api.store['shopping']!.values.where((r) => r['title'] == '酸奶 200g'), hasLength(1));
      expect(state.outbox.entries.where((e) => e.resource == 'shopping'), isEmpty);

      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    });

    testWidgets('窄屏 320×600：多类型草稿不溢出、可在滚动区域内完成输入/勾选并确认写入', (tester) async {
      tester.view.physicalSize = const Size(320, 600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      final api = _ReuseApi();
      final state = _TestState(api)
        ..shopping = [
          _row('s-yog', '酸奶 200g', '1盒', claimedBy: 'id:mom'),
          _row('s-rice', '大米 5kg', '1袋'),
        ];
      final run = _run([
        _ij('r-yog', '酸奶 200g', status: 'partial', qtyText: '3盒', shoppingItemId: 's-yog', planned: 3, purchased: 2, remaining: 1),
        _ij('r-rice', '大米 5kg', status: 'remaining', qtyText: '1袋', shoppingItemId: 's-rice', planned: 3, remaining: 3),
        _ij('r-oil', '花生油 5L', status: 'substitute', qtyText: '1桶', shoppingItemId: 's-oil', planned: 1, substitute: 1),
        _ij('r-tissue', '纸巾', kind: 'extra', status: 'extra', qtyText: '1提'),
      ]);
      final draft = _draftOf(run, List<Map<String, dynamic>>.from(state.shopping), actuals: {'r-oil': _subActual});
      PurchaseReuseSheetResult? result;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => Center(
              child: ElevatedButton(
                key: const ValueKey('open-reuse-sheet-direct'),
                onPressed: () async {
                  result = await showPurchaseReuseSheet(ctx, state: state, draft: draft, onRefresh: () => draft);
                },
                child: const Text('打开草稿'),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.byKey(const ValueKey('open-reuse-sheet-direct')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('purchase-reuse-preview-header')), findsOneWidget);

      // 在滚动区域内滚到总量输入框并输入 3 盒。
      final total = find.byKey(const ValueKey('purchase-reuse-total-r-yog'));
      await tester.ensureVisible(total);
      await tester.pumpAndSettle();
      await tester.enterText(total, '3盒');
      await tester.pumpAndSettle();
      // 滚到勾选框并勾选。
      final check = find.byKey(const ValueKey('purchase-reuse-check-r-yog'));
      await tester.ensureVisible(check);
      await tester.pumpAndSettle();
      await tester.tap(check);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(_reuseHeaderText(tester), '将添加到家庭共享购物清单：更新 1 项、新增 0 项');
      // 滚到底部（确认按钮在固定底栏，始终可见可点）。
      final confirm = find.byKey(const ValueKey('purchase-reuse-confirm'));
      await tester.ensureVisible(confirm);
      await tester.pumpAndSettle();
      expect(_reuseConfirmButton(tester).onPressed, isNotNull);
      expect(tester.takeException(), isNull);
      await tester.tap(confirm);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const ValueKey('purchase-reuse-confirm')), findsNothing, reason: '确认后 sheet 关闭');
      expect(result, isNotNull);
      expect(result!.written, 1);
      expect(api.upserts, hasLength(1));
      expect(api.upserts.single.$2['id'], 's-yog');
      expect(api.upserts.single.$2['qty'], '3盒');
      expect(state.shopping.firstWhere((r) => r['id'] == 's-yog')['qty'], '3盒');
      expect(state.shopping.firstWhere((r) => r['id'] == 's-yog')['claimed_by'], 'id:mom');
      expect(state.shopping, hasLength(2));
    });
  });

  _registerContractTests();
}

// ---------------------------------------------------------------------------
// Widget 测试辅助
// ---------------------------------------------------------------------------

Future<void> _pumpHub(
  WidgetTester tester,
  AppState state,
  PurchaseReuseRepository repo, {
  Size size = const Size(420, 1400),
  Key? key,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    home: FamilyHubPage(key: key, state: state, reuseRepository: repo),
  ));
  await tester.pumpAndSettle();
}

Checkbox _reuseCheckbox(WidgetTester tester, String key) =>
    tester.widget<Checkbox>(find.byKey(ValueKey(key)));

FilledButton _reuseConfirmButton(WidgetTester tester) =>
    tester.widget<FilledButton>(find.byKey(const ValueKey('purchase-reuse-confirm')));

String _reuseHeaderText(WidgetTester tester) =>
    tester.widget<Text>(find.byKey(const ValueKey('purchase-reuse-preview-header'))).data ?? '';

/// 测试辅助：ShoppingRun 没有 toJson；用反射式重建视图 JSON 走 repository 的解析路径。
extension on ShoppingRun {
  Map<String, dynamic> toJsonViewForTest() => <String, dynamic>{
        'run_id': runId,
        'title': title,
        'status': status,
        'version': version,
        'receipt_id': receiptId,
        'claimed_by': null,
        'items': [
          for (final it in items)
            <String, dynamic>{
              'id': it.id,
              'kind': it.kind,
              'status': it.status,
              'title': it.title,
              'qty_text': it.qtyText,
              'unit': it.unit,
              'shopping_item_id': it.shoppingItemId,
              'planned_qty': it.plannedQty,
              'purchased_qty': it.purchasedQty,
              'substitute_qty': it.substituteQty,
              'remaining_qty': it.remainingQty,
              'claim_released': it.claimReleased,
              'claimed_by': it.claimedBy,
            },
        ],
      };
}

// ---------------------------------------------------------------------------
// 真实服务端契约夹具（逐字段照 server 输出，不经过客户端模型重建）：
// - GET /api/purchase-flow/shopping-runs/recent → 200 `{run}` / `{run:null}`
//   （server/src/routes/purchase-flow.ts:103 → getRecentMatchedShoppingRun → buildRunView）
// - GET /api/purchase-flow/receipts/:receipt_id → 顶层 PurchaseReceiptView，
//   payload.items 行为 normalizePurchasePayload 保存的真实格式：`name` + 字符串 `qty` + 独立 `unit`
//   + `substitute_for_shopping_item_id`（值可为 planned run item id 或 shopping_item_id）。
// ---------------------------------------------------------------------------

Map<String, dynamic> _serverRecentRunView() => <String, dynamic>{
      'run_id': 'run-1',
      'title': '周末采购',
      'status': 'matched',
      'version': 2,
      'receipt_id': 'rc-1',
      'items': <Map<String, dynamic>>[
        // 计划 3 桶 → 实购 2 桶 → partial，剩 1 桶。
        <String, dynamic>{
          'id': 'ri-oil', 'kind': 'planned', 'shopping_item_id': 's-oil',
          'title': '花生油 5L', 'qty_text': '3桶', 'unit': null,
          'planned_qty': 3, 'purchased_qty': 2, 'substitute_qty': 0,
          'remaining_qty': 1, 'status': 'partial',
          'claim_released': false, 'claimed_by': 'mom',
        },
        // 大米没买到原品，用替代品顶上：DB kind 仍是 planned，status=substitute。
        <String, dynamic>{
          'id': 'ri-rice', 'kind': 'planned', 'shopping_item_id': 's-rice',
          'title': '大米 5kg', 'qty_text': '1袋', 'unit': null,
          'planned_qty': 1, 'purchased_qty': 0, 'substitute_qty': 1,
          'remaining_qty': 0, 'status': 'substitute',
          'claim_released': false, 'claimed_by': 'dad',
        },
        // 买齐。
        <String, dynamic>{
          'id': 'ri-egg', 'kind': 'planned', 'shopping_item_id': 's-egg',
          'title': '鸡蛋', 'qty_text': '10个', 'unit': null,
          'planned_qty': 10, 'purchased_qty': 10, 'substitute_qty': 0,
          'remaining_qty': 0, 'status': 'bought',
          'claim_released': false, 'claimed_by': 'dad',
        },
        // 上次没买、仍待购；匹配时认领已释放。
        <String, dynamic>{
          'id': 'ri-milk', 'kind': 'planned', 'shopping_item_id': 's-milk',
          'title': '牛奶 250ml', 'qty_text': '3盒', 'unit': null,
          'planned_qty': 3, 'purchased_qty': 0, 'substitute_qty': 0,
          'remaining_qty': 3, 'status': 'remaining',
          'claim_released': true, 'claimed_by': null,
        },
        // 临时加购：kind/status 都是 extra，qty_text 是纯数字，无 shopping_item_id/认领。
        <String, dynamic>{
          'id': 'ri-gum', 'kind': 'extra', 'shopping_item_id': null,
          'title': '口香糖', 'qty_text': '1', 'unit': null,
          'planned_qty': 0, 'purchased_qty': 1, 'substitute_qty': 0,
          'remaining_qty': 0, 'status': 'extra',
          'claim_released': false, 'claimed_by': null,
        },
      ],
      'summary': <String, int>{
        'planned': 0, 'bought': 1, 'partial': 1, 'remaining': 1,
        'substitute': 1, 'extra': 1,
      },
      'created_at': '2026-12-26T09:00:00.000Z',
      'updated_at': '2026-12-26T10:05:00.000Z',
      'matched_at': '2026-12-26T10:00:00.000Z',
      'undone_at': null,
    };

/// 服务端 buildReceiptView 输出形状（顶层即 receipt 视图，payload 已解析为对象）。
Map<String, dynamic> _serverReceiptView(List<Map<String, dynamic>> items) =>
    <String, dynamic>{
      'receipt_id': 'rc-1',
      'owner_id': 'm-me',
      'status': 'committed',
      'version': 3,
      'payload': <String, dynamic>{
        'items': items,
        'amounts': <String, dynamic>{'paid_cents': 8850},
      },
      'payload_hash': 'h',
      'amounts': <String, dynamic>{
        'ok': true, 'paid_cents': 8850, 'discount_cents': 0,
        'surcharge_cents': 0, 'issues': <dynamic>[], 'warnings': <dynamic>[],
      },
      'steps': <String, dynamic>{},
      'completed_steps': <String>['receipt', 'ledger', 'shopping', 'pantry'],
      'pending_steps': <String>[],
      'failed_steps': <String>[],
      'undone_steps': <String>[],
      'result': <String, dynamic>{'ok': true},
      'txn_id': 'tx-1',
      'run_id': 'run-1',
      'ai_batch_id': null,
      'ai_link': null,
      'created_at': '2026-12-26T10:00:00.000Z',
      'updated_at': '2026-12-26T10:00:05.000Z',
      'committed_at': '2026-12-26T10:00:05.000Z',
      'undone_at': null,
      'idempotent': false,
    };

/// 匹配完成后的家庭购物清单（服务端 applyRunPlan 回写后的真实状态）：
/// partial 项数量已被改成剩余量、买齐/替代的原项已完成、remaining 项原样待购。
List<Map<String, dynamic>> _serverFamilyShoppingAfterMatch() =>
    <Map<String, dynamic>>[
      <String, dynamic>{
        'id': 's-oil', 'title': '花生油 5L', 'qty': '1桶',
        'claimed_by': 'mom', 'is_done': 0, 'added_by': 'mom',
      },
      <String, dynamic>{
        'id': 's-rice', 'title': '大米 5kg', 'qty': '1袋',
        'claimed_by': 'dad', 'is_done': 1, 'added_by': 'mom',
      },
      <String, dynamic>{
        'id': 's-egg', 'title': '鸡蛋', 'qty': '10个',
        'claimed_by': 'dad', 'is_done': 1, 'added_by': 'mom',
      },
      <String, dynamic>{
        'id': 's-milk', 'title': '牛奶 250ml', 'qty': '3盒',
        'claimed_by': null, 'is_done': 0, 'added_by': 'mom',
      },
    ];

ShoppingRun _runFromServerView() =>
    ShoppingRun.fromJson(_serverRecentRunView());

void _registerContractTests() {
group('真实服务端契约：server 视图 → PurchaseReuseRepository → ReuseDraft', () {
  test('recent 200 {run}：snake_case 字段、状态、数量、认领映射与 buildRunView 完全一致', () async {
    final api = _ReuseApi();
    api.jsonByPath[PurchaseReuseRepository.recentPath] = <String, dynamic>{
      'run': _serverRecentRunView(),
    };
    final run = await PurchaseReuseRepository(_TestState(api)).fetchRecent();

    expect(run, isNotNull);
    expect(run!.runId, 'run-1');
    expect(run.title, '周末采购');
    expect(run.status, 'matched');
    expect(run.version, 2);
    expect(run.receiptId, 'rc-1');
    expect(run.matchedAt, '2026-12-26T10:00:00.000Z');
    expect(run.undoneAt, isNull);
    expect(run.createdAt, '2026-12-26T09:00:00.000Z');
    expect(run.updatedAt, '2026-12-26T10:05:00.000Z');
    expect(run.items.map((it) => it.id).toList(),
        ['ri-oil', 'ri-rice', 'ri-egg', 'ri-milk', 'ri-gum']);
    // 服务端 planned 行的结果在 status（DB kind 仍是 planned / extra 行 kind=status=extra）。
    expect(run.items.map(reuseKindOf).toList(), <ReuseKind>[
      ReuseKind.partial, ReuseKind.substitute, ReuseKind.bought,
      ReuseKind.remaining, ReuseKind.extra,
    ]);
    final oil = run.items[0];
    expect(oil.kind, 'planned');
    expect(<num>[oil.plannedQty, oil.purchasedQty, oil.substituteQty, oil.remainingQty],
        <num>[3, 2, 0, 1]);
    expect(oil.shoppingItemId, 's-oil');
    expect(oil.qtyText, '3桶');
    expect(oil.claimedBy, 'mom');
    expect(oil.claimReleased, isFalse);
    final rice = run.items[1];
    expect(rice.status, 'substitute');
    expect(rice.substituteQty, 1);
    expect(rice.remainingQty, 0);
    final milk = run.items[3];
    expect(milk.claimReleased, isTrue);
    expect(milk.claimedBy, isNull);
    expect(milk.qtyText, '3盒');
    final gum = run.items[4];
    expect(gum.shoppingItemId, isNull);
    expect(gum.qtyText, '1');
    expect(gum.unit, isNull);
    expect(gum.plannedQty, 0);
    expect(gum.purchasedQty, 1);
    // summary 由客户端按 status 计数：与服务端 summary 一致。
    expect(run.summary.bought, 1);
    expect(run.summary.partial, 1);
    expect(run.summary.remaining, 1);
    expect(run.summary.substitute, 1);
    expect(run.summary.extra, 1);
    expect(run.summary.planned, 0);
    expect(api.requested, ['GET /api/purchase-flow/shopping-runs/recent']);
  });

  test('recent 200 {run:null} → null（保留手工入口，不伪造草稿）', () async {
    final api = _ReuseApi();
    api.jsonByPath[PurchaseReuseRepository.recentPath] = <String, dynamic>{'run': null};
    expect(await PurchaseReuseRepository(_TestState(api)).fetchRecent(), isNull);
  });

  test('替代实际明细：payload 行是 name（不是 title）+ 裸数字 qty + 独立 unit → 合成可读数量', () async {
    final api = _ReuseApi();
    api.jsonByPath['/api/purchase-flow/receipts/rc-1'] = _serverReceiptView(<Map<String, dynamic>>[
      // 真实 normalizePurchasePayload 输出：name / qty 字符串 / unit 独立字段，
      // substitute_for_shopping_item_id 指向 shopping_item_id。
      <String, dynamic>{
        'name': '玉米油 4L', 'qty': '2', 'unit': '桶', 'price': 59.9,
        'shopping_item_id': null, 'substitute_for_shopping_item_id': 's-rice',
      },
      // 同一替代目标分两行购入（如两次称重/两件扫码）→ 同单位累加。
      <String, dynamic>{
        'name': '玉米油 4L', 'qty': '1', 'unit': '桶', 'price': 29.9,
        'shopping_item_id': null, 'substitute_for_shopping_item_id': 's-rice',
      },
      // 普通行（没有 substitute_for_shopping_item_id）不参与替代明细。
      <String, dynamic>{
        'name': '鸡蛋', 'qty': '1', 'unit': '盒', 'price': 12.0,
        'shopping_item_id': 's-egg',
      },
    ]);
    final run = _runFromServerView();
    final actuals =
        await PurchaseReuseRepository(_TestState(api)).fetchSubstituteActuals(run);

    expect(actuals.keys.toList(), ['ri-rice']);
    expect(actuals['ri-rice']!.title, '玉米油 4L');
    expect(actuals['ri-rice']!.qtyText, '3桶');
    expect(actuals['ri-rice']!.isUsable, isTrue);
    expect(api.requested, ['GET /api/purchase-flow/receipts/rc-1']);
  });

  test('替代实际明细：substitute_for_shopping_item_id 指向 run item id、qty 已带单位时不重复拼单位', () async {
    final api = _ReuseApi();
    api.jsonByPath['/api/purchase-flow/receipts/rc-1'] = _serverReceiptView(<Map<String, dynamic>>[
      <String, dynamic>{
        'name': '金龙鱼玉米油', 'qty': '2桶', 'unit': '桶',
        'substitute_for_shopping_item_id': 'ri-rice',
      },
    ]);
    final actuals = await PurchaseReuseRepository(_TestState(api))
        .fetchSubstituteActuals(_runFromServerView());
    expect(actuals['ri-rice']!.title, '金龙鱼玉米油');
    expect(actuals['ri-rice']!.qtyText, '2桶');
  });

  test('替代实际明细：单位不同/不可解析时不猜测换算，原样并列', () async {
    final api = _ReuseApi();
    api.jsonByPath['/api/purchase-flow/receipts/rc-1'] = _serverReceiptView(<Map<String, dynamic>>[
      <String, dynamic>{
        'name': '玉米油 4L', 'qty': '1', 'unit': '桶',
        'substitute_for_shopping_item_id': 's-rice',
      },
      <String, dynamic>{
        'name': '小瓶玉米油', 'qty': '500', 'unit': 'ml',
        'substitute_for_shopping_item_id': 's-rice',
      },
    ]);
    final actuals = await PurchaseReuseRepository(_TestState(api))
        .fetchSubstituteActuals(_runFromServerView());
    expect(actuals['ri-rice']!.title, '玉米油 4L / 小瓶玉米油');
    expect(actuals['ri-rice']!.qtyText, '1桶 + 500ml');
  });

  test('草稿：partial 原项已被回写为剩余 1 桶 → 填总量 3 桶才更新原项为 3 桶；替代品确认后才可勾选且用实际名称/数量', () async {
    final api = _ReuseApi();
    api.jsonByPath['/api/purchase-flow/receipts/rc-1'] = _serverReceiptView(<Map<String, dynamic>>[
      <String, dynamic>{
        'name': '玉米油 4L', 'qty': '2', 'unit': '桶',
        'substitute_for_shopping_item_id': 's-rice',
      },
    ]);
    final repo = PurchaseReuseRepository(_TestState(api));
    final run = _runFromServerView();
    final actuals = await repo.fetchSubstituteActuals(run);
    var ids = 0;
    var draft = ReuseDraft.fromRun(
      run,
      _serverFamilyShoppingAfterMatch(),
      substituteActuals: actuals,
      idGenerator: () => 'new-${++ids}',
    );

    // partial：草稿读到的是服务端回写后的“已有 1 桶待购”，不会当成想买 1 桶。
    final oil = draft.lineById('ri-oil')!;
    expect(oil.kind, ReuseKind.partial);
    expect(oil.originalState, ReuseOriginalState.active);
    expect(oil.currentItemId, 's-oil');
    expect(oil.currentQtyText, '1桶');
    expect(oil.selected, isFalse);
    expect(oil.plan.ready, isFalse);
    expect(oil.plan.blocker, contains('已有 1 桶 待购'));
    draft = draft.updateLine('ri-oil', (l) => l.copyWith(selected: true, totalInput: '3桶'));
    final oilPlan = draft.lineById('ri-oil')!.plan;
    expect(oilPlan.ready, isTrue);
    expect(oilPlan.write!.isUpdate, isTrue);
    expect(oilPlan.write!.id, 's-oil');
    expect(oilPlan.write!.title, '花生油 5L');
    expect(oilPlan.write!.qty, '3桶');
    expect(oilPlan.note, contains('补差额 2 桶'));

    // 替代品：实际名称/数量来自 payload 的 name；默认不选、未确认不可勾。
    final rice = draft.lineById('ri-rice')!;
    expect(rice.kind, ReuseKind.substitute);
    // 替代行恒为“仅新增”，不依赖原项状态（原大米项在服务端已因买齐而完成）。
    expect(rice.isAddOnlyKind, isTrue);
    expect(rice.needsAsNewChoice, isFalse);
    expect(rice.selected, isFalse);
    expect(rice.substituteActual!.title, '玉米油 4L');
    expect(rice.substituteActual!.qtyText, '2桶');
    expect(rice.newItemId, 'new-2'); // 行顺序：ri-oil=new-1, ri-rice=new-2
    draft = draft.updateLine('ri-rice', (l) => l.copyWith(selected: true));
    expect(draft.selectedReadyLines.map((l) => l.item.id), isNot(contains('ri-rice')));
    expect(draft.lineById('ri-rice')!.plan.ready, isFalse);
    draft = draft.updateLine('ri-rice', (l) => l.copyWith(substituteConfirmed: true));
    final ricePlan = draft.lineById('ri-rice')!.plan;
    expect(ricePlan.ready, isTrue);
    expect(ricePlan.write!.isUpdate, isFalse);
    expect(ricePlan.write!.id, 'new-2');
    expect(ricePlan.write!.title, '玉米油 4L');
    expect(ricePlan.write!.qty, '2桶');

    // 买齐项原项已完成：不默认勾选，需明确“作为新项添加”。
    final egg = draft.lineById('ri-egg')!;
    expect(egg.kind, ReuseKind.bought);
    expect(egg.originalState, ReuseOriginalState.done);
    expect(egg.selected, isFalse);
    // remaining：原项仍待购 3 盒，填同样总量无需补差额（不会误改）。
    final milk = draft.lineById('ri-milk')!;
    expect(milk.kind, ReuseKind.remaining);
    expect(milk.originalState, ReuseOriginalState.active);
    expect(milk.currentQtyText, '3盒');
    draft = draft.updateLine('ri-milk', (l) => l.copyWith(selected: true, totalInput: '3盒'));
    expect(draft.lineById('ri-milk')!.plan.ready, isFalse);
    expect(draft.lineById('ri-milk')!.plan.blocker, contains('无需补差额'));
    // extra 默认不选。
    expect(draft.lineById('ri-gum')!.selected, isFalse);

    final writes = draft.selectedWrites();
    expect(writes.map((w) => '${w.isUpdate ? 'update' : 'add'}:${w.id}:${w.title}:${w.qty}').toList(), <String>[
      'update:s-oil:花生油 5L:3桶',
      'add:new-2:玉米油 4L:2桶',
    ]);
  });
});

}
