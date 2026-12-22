import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lifeos_app/pages/kitchen_page.dart';
import 'package:lifeos_app/pages/pantry_insights_page.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/kitchen.dart';
import 'package:lifeos_app/utils/kitchen_insights.dart';

// -----------------------------------------------------------------------------
// 假 AppState：只操作内存列表，不触发网络 / SharedPreferences / outbox。
// -----------------------------------------------------------------------------

class _FakeAppState extends AppState {
  _FakeAppState({List<Map<String, dynamic>>? pantry}) {
    pantryItems = pantry ?? <Map<String, dynamic>>[];
    recipes = <Map<String, dynamic>>[];
    mealPlans = <Map<String, dynamic>>[];
  }

  final List<(String, String)> addShoppingCalls = <(String, String)>[];
  final List<Map<String, dynamic>> savedPantry = <Map<String, dynamic>>[];
  int syncCalls = 0;
  Object? addShoppingError;

  @override
  Future<void> syncAll() async {
    syncCalls++;
  }

  @override
  Future<void> savePantryItem(Map<String, dynamic> item, {num? minQty}) async {
    final row = Map<String, dynamic>.from(item);
    final raw = minQty ?? row['min_qty'];
    if (raw != null) row['min_qty'] = normalizeMinQty(raw);
    savedPantry.add(Map<String, dynamic>.from(row));
    row['id'] ??= 'pantry-new-${savedPantry.length}';
    pantryItems = [
      row,
      ...pantryItems.where((e) => e['id']?.toString() != row['id']?.toString()),
    ];
    notifyListeners();
  }

  @override
  Future<void> addShoppingItem(String title, {String qty = ''}) async {
    if (addShoppingError != null) throw addShoppingError!;
    addShoppingCalls.add((title, qty));
  }
}

Map<String, dynamic> _row(
  String id,
  String name, {
  String? qty,
  dynamic minQty,
  String? expiry,
  String? deletedAt,
}) => <String, dynamic>{
  'id': id,
  'name': name,
  'qty': qty,
  'min_qty': minQty,
  'expiry_date': expiry,
  'deleted_at': deletedAt,
};

const String _today = '2026-12-20';

const List<Map<String, dynamic>> _sample = <Map<String, dynamic>>[
  // 牛奶（临期 + 低库存）：min 5, 当前 2 → 8
  {
    'id': 'milk-a',
    'name': '牛奶',
    'qty': '2盒',
    'min_qty': 5,
    'expiry_date': '2026-12-21',
  },
  // 牛奶（已过期 + 低库存）：min 2, 当前 1 → 3；同名合并 8+3=11 盒
  {
    'id': 'milk-b',
    'name': ' 牛奶 ',
    'qty': '1 盒',
    'min_qty': 2,
    'expiry_date': '2026-12-18',
  },
  // 牛奶（新鲜、库存充足）：不产生原因
  {
    'id': 'milk-c',
    'name': '牛奶',
    'qty': '10盒',
    'min_qty': 0,
    'expiry_date': '2027-01-10',
  },
  // 鸡蛋（无到期、低库存）：min 10, 当前 6 → 14
  {'id': 'egg', 'name': '鸡蛋', 'qty': '6个', 'min_qty': 10, 'expiry_date': null},
  // 面包（临期不低库存）：+1 个
  {
    'id': 'bread',
    'name': '面包',
    'qty': '1个',
    'min_qty': 0,
    'expiry_date': '2026-12-23',
  },
  // 盐（新鲜、无最低库存）：不产生原因
  {
    'id': 'salt',
    'name': '盐',
    'qty': '500g',
    'min_qty': 0,
    'expiry_date': '2027-06-01',
  },
  // 软删行：页面必须排除
  {
    'id': 'gone',
    'name': '已删除食材',
    'qty': '1个',
    'min_qty': 99,
    'expiry_date': '2020-01-01',
    'deleted_at': '2026-12-19T10:00:00.000Z',
  },
];

Future<void> _unmount(WidgetTester tester) async {
  // 卸载页面，让 SnackBar 计时器随之释放，避免 pending timer。
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 6));
}

Future<void> _pumpInsights(
  WidgetTester tester,
  _FakeAppState state, {
  String? today = _today,
  Size size = const Size(420, 900),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF2563EB)),
      ),
      home: PantryInsightsPage(state: state, today: today),
    ),
  );
}

void main() {
  // ===========================================================================
  // 纯逻辑（与后端 server/src/lib/kitchen-insights.ts 同口径）
  // ===========================================================================
  group('数量解析与低库存', () {
    test('parseQtyNumber：自由文本安全提取第一个正数', () {
      expect(parseQtyNumber('2个'), 2);
      expect(parseQtyNumber('500 g'), 500);
      expect(parseQtyNumber('1.5kg'), 1.5);
      expect(parseQtyNumber('约 3 瓶'), 3);
      expect(parseQtyNumber('1,000g'), 1000);
      expect(parseQtyNumber('1,000,000g'), 1000000);
      expect(parseQtyNumber('２个'), 2);
      expect(parseQtyNumber('１．５kg'), 1.5);
      expect(parseQtyNumber('2-3个'), 2);
      expect(parseQtyNumber('+2个'), 2);
      expect(parseQtyNumber(3), 3);
      // 无法解析 / 0 / 负 → null，不算低库存
      expect(parseQtyNumber('半块'), isNull);
      expect(parseQtyNumber(''), isNull);
      expect(parseQtyNumber('0个'), isNull);
      expect(parseQtyNumber('-2个'), isNull);
      expect(parseQtyNumber(null), isNull);
      expect(parseQtyNumber(-1), isNull);
      expect(parseQtyNumber(0), isNull);
    });

    test('extractQtyUnit：保留单位文本，无单位返回 null', () {
      expect(extractQtyUnit('500 g'), 'g');
      expect(extractQtyUnit('2个'), '个');
      expect(extractQtyUnit('1.5kg'), 'kg');
      expect(extractQtyUnit('约 3 瓶'), '瓶');
      expect(extractQtyUnit('3'), isNull);
      expect(extractQtyUnit('半块'), isNull);
      expect(extractQtyUnit(null), isNull);
    });

    test('normalizeMinQty：仅接受有限正数，其余归 0', () {
      expect(normalizeMinQty(3), 3);
      expect(normalizeMinQty(2.5), 2.5);
      expect(normalizeMinQty('2.5'), 2.5);
      expect(normalizeMinQty(0), 0);
      expect(normalizeMinQty(-1), 0);
      expect(normalizeMinQty('abc'), 0);
      expect(normalizeMinQty(''), 0);
      expect(normalizeMinQty(null), 0);
      expect(normalizeMinQty(double.nan), 0);
      expect(normalizeMinQty(double.infinity), 0);
    });

    test('evaluateLowStock：min>0、当前为正数且小于 min 才算低库存', () {
      expect(evaluateLowStock('2个', 3), isTrue);
      expect(evaluateLowStock('1 盒', 2), isTrue);
      expect(evaluateLowStock('2.5', 3), isTrue);
      // 等于阈值不算低库存
      expect(evaluateLowStock('3个', 3), isFalse);
      expect(evaluateLowStock('5', 3), isFalse);
      // 无法解析 / 0 / 负 → 不算低库存
      expect(evaluateLowStock('0个', 3), isFalse);
      expect(evaluateLowStock('', 3), isFalse);
      expect(evaluateLowStock('半块', 3), isFalse);
      expect(evaluateLowStock('-1个', 3), isFalse);
      expect(evaluateLowStock(null, 3), isFalse);
      // 未启用阈值
      expect(evaluateLowStock('0.5', 0), isFalse);
      expect(evaluateLowStock('1', null), isFalse);
    });

    test('formatQtyNumber：去掉无意义小数尾零', () {
      expect(formatQtyNumber(8.0), '8');
      expect(formatQtyNumber(8), '8');
      expect(formatQtyNumber(3.5), '3.5');
      expect(formatQtyNumber(1.0), '1');
      expect(formatQtyNumber(2.25), '2.25');
    });
  });

  group('北京时间日期与到期分类', () {
    test('todayYmdBeijing：UTC+8 跨日边界', () {
      expect(todayYmdBeijing(DateTime.utc(2026, 12, 19, 15, 59)), '2026-12-19');
      expect(todayYmdBeijing(DateTime.utc(2026, 12, 19, 16, 0)), '2026-12-20');
      expect(todayYmdBeijing(DateTime.utc(2026, 12, 20, 15, 59)), '2026-12-20');
      expect(todayYmdBeijing(DateTime.utc(2026, 12, 20, 16, 0)), '2026-12-21');
      expect(
        RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(todayYmdBeijing()),
        isTrue,
      );
    });

    test('normalizeYmd：严格 YYYY-MM-DD + 真实日历日', () {
      expect(normalizeYmd('2026-12-20'), '2026-12-20');
      expect(normalizeYmd(' 2026-12-20 '), '2026-12-20');
      expect(normalizeYmd('2028-02-29'), '2028-02-29');
      expect(normalizeYmd('2026-02-29'), isNull);
      expect(normalizeYmd('2026-02-30'), isNull);
      expect(normalizeYmd('2026-13-01'), isNull);
      expect(normalizeYmd('2026-00-10'), isNull);
      expect(normalizeYmd('2026-1-5'), isNull);
      expect(normalizeYmd('2026-12-20T00:00:00Z'), isNull);
      expect(normalizeYmd(''), isNull);
      expect(normalizeYmd(null), isNull);
      expect(normalizeYmd(20261220), isNull);
    });

    test('classifyExpiry：0/3 天 soon、4 天 fresh、昨天 expired', () {
      final expired = classifyExpiry('2026-12-19', _today);
      expect(expired.status, kPantryStatusExpired);
      expect(expired.expiryDays, -1);
      expect(expired.risk, 91);

      final today0 = classifyExpiry('2026-12-20', _today);
      expect(today0.status, kPantryStatusSoon);
      expect(today0.expiryDays, 0);
      expect(today0.risk, 80);

      final d1 = classifyExpiry('2026-12-21', _today);
      expect(d1.status, kPantryStatusSoon);
      expect(d1.expiryDays, 1);
      expect(d1.risk, 75);

      final d3 = classifyExpiry('2026-12-23', _today);
      expect(d3.status, kPantryStatusSoon);
      expect(d3.expiryDays, 3);
      expect(d3.risk, 65);

      final d4 = classifyExpiry('2026-12-24', _today);
      expect(d4.status, kPantryStatusFresh);
      expect(d4.expiryDays, 4);
      expect(d4.risk, 60);

      final d5 = classifyExpiry('2026-12-25', _today);
      expect(d5.status, kPantryStatusFresh);
      expect(d5.expiryDays, 5);
      expect(d5.risk, 58);

      // 新鲜风险分下限 10
      final d30 = classifyExpiry('2027-01-19', _today);
      expect(d30.status, kPantryStatusFresh);
      expect(d30.expiryDays, 30);
      expect(d30.risk, 10);
      expect(classifyExpiry('2099-01-01', _today).risk, 10);
    });

    test('classifyExpiry：非法/缺失到期日兜底为 no_expiry，不抛错', () {
      for (final raw in <dynamic>[
        '2026-02-30',
        'abc',
        '',
        null,
        '2026-1-5',
        123,
      ]) {
        final r = classifyExpiry(raw, _today);
        expect(r.status, kPantryStatusNoExpiry, reason: 'raw=$raw');
        expect(r.expiryDays, isNull);
        expect(r.risk, kRiskNoExpiry);
        expect(r.expiryDate, isNull);
      }
    });

    test('风险排序：过期 > 临期 > 新鲜 > 无到期；越临近/越过期越高，封顶 100', () {
      expect(classifyExpiry('2026-12-19', _today).risk, 91);
      expect(classifyExpiry('2026-12-18', _today).risk, 92);
      expect(classifyExpiry('2020-01-01', _today).risk, 100);
      expect(classifyExpiry('2026-12-20', _today).risk, 80);
      expect(classifyExpiry('2026-12-23', _today).risk, 65);
      expect(classifyExpiry('2026-12-24', _today).risk, 60);
      expect(expiryRisk(kPantryStatusNoExpiry, null), 5);
      // 临期最低 65 > 新鲜最高 60 > 无到期 5；过期最低 91 > 临期最高 80
      expect(
        expiryRisk(kPantryStatusSoon, kPantrySoonDays) >
            expiryRisk(kPantryStatusFresh, kPantrySoonDays + 1),
        isTrue,
      );
      expect(
        expiryRisk(kPantryStatusExpired, -1) > expiryRisk(kPantryStatusSoon, 0),
        isTrue,
      );
      expect(expiryRisk(kPantryStatusFresh, null), 60);
      expect(expiryRisk(kPantryStatusSoon, -5), 80);
    });

    test('diffDaysYmd 跨月/跨年', () {
      expect(diffDaysYmd('2026-12-31', '2027-01-01'), 1);
      expect(diffDaysYmd('2026-12-20', '2026-12-19'), -1);
      expect(diffDaysYmd('2026-01-01', '2027-01-01'), 365);
      expect(diffDaysYmd('2028-01-01', '2029-01-01'), 366);
    });
  });

  group('建议采购聚合', () {
    test('suggestedQtyForItem：min*2-当前，至少 1；非低库存为 1', () {
      expect(suggestedQtyForItem({'qty': '2盒', 'min_qty': 5}), 8);
      expect(suggestedQtyForItem({'qty': '1 盒', 'min_qty': 2}), 3);
      expect(suggestedQtyForItem({'qty': '2.5', 'min_qty': 3}), 3.5);
      // 仅在显式 low_stock 为 true 但算出来 <=0 时兜底 1
      expect(
        suggestedQtyForItem({'qty': '2', 'min_qty': 1, 'low_stock': true}),
        1,
      );
      // 已计算洞察的条目以显式 low_stock 为准
      expect(
        suggestedQtyForItem({
          'qty': '1',
          'min_qty': 5,
          'low_stock': false,
          'status': kPantryStatusSoon,
        }),
        1,
      );
      expect(suggestedQtyForItem({'qty': '1个', 'min_qty': 0}), 1);
      expect(suggestedQtyForItem({'qty': '', 'min_qty': 5}), 1);
    });

    test('normalizePantryName：全角/空白折叠/小写', () {
      expect(normalizePantryName(' 牛奶  '), '牛奶');
      expect(normalizePantryName('ＭＩＬＫ'), 'milk');
      expect(normalizePantryName('Milk　粉'), 'milk 粉');
      expect(normalizePantryName('a   b'), 'a b');
      expect(normalizePantryName(null), '');
      expect(normalizePantryName(123), '');
    });

    test('computeKitchenInsights：汇总、同名合并、原因并集、数量和与排序', () {
      final rows = <Map<String, dynamic>>[
        _row('p1', '牛奶', qty: '2盒', minQty: 5, expiry: '2026-12-21'),
        _row('p2', ' 牛奶 ', qty: '1 盒', minQty: 2, expiry: '2026-12-18'),
        _row('p3', '牛奶', qty: '10盒', minQty: 0, expiry: '2027-01-10'),
        _row('p4', '鸡蛋', qty: '6个', minQty: 10, expiry: null),
        _row('p5', '面包', qty: '1个', minQty: 0, expiry: '2026-12-23'),
        _row('p6', '盐', qty: '500g', minQty: 0, expiry: '2027-06-01'),
        _row('p7', 'ＭＩＬＫ', qty: '1', minQty: 2, expiry: '2027-03-01'),
        _row('p8', ' milk ', qty: '0.5', minQty: 1, expiry: '2027-03-01'),
      ];
      final r = computeKitchenInsights(rows, today: _today);
      expect(r['today'], _today);
      final items = (r['items'] as List).cast<Map<String, dynamic>>();
      expect(items.length, 8);
      // 原字段保留 + 追加字段
      expect(items[0]['id'], 'p1');
      expect(items[0]['name'], '牛奶');
      expect(items[0]['qty'], '2盒');
      expect(items[0]['status'], kPantryStatusSoon);
      expect(items[0]['expiry_days'], 1);
      expect(items[0]['low_stock'], isTrue);
      expect(items[0]['risk'], 75);
      expect(items[0]['min_qty'], 5);
      // 无法解析 min_qty / 负值 → 归 0
      expect(
        computePantryItem(
          _row('x', 'x', qty: '1', minQty: -3),
          _today,
        )['min_qty'],
        0,
      );
      expect(
        computePantryItem(
          _row('x', 'x', qty: '1', minQty: 'bad'),
          _today,
        )['low_stock'],
        isFalse,
      );
      // 汇总
      expect(r['summary'], {
        'total': 8,
        'expired': 1,
        'soon': 2,
        'low_stock': 5, // p1,p2,p4,p7,p8
      });

      final suggestions = (r['shopping_suggestions'] as List)
          .cast<Map<String, dynamic>>();
      // 排序：max_risk 降序；同分按归一化名称码点升序
      expect(suggestions.map((s) => s['name']).toList(), [
        '牛奶',
        '面包',
        'ＭＩＬＫ',
        '鸡蛋',
      ]);
      expect(suggestions.map((s) => s['max_risk']).toList(), [92, 65, 10, 5]);

      final milk = suggestions.firstWhere((s) => s['normalized_name'] == '牛奶');
      expect(milk['suggested_qty'], 11); // 8 + 3；p3 无原因不参与
      expect(milk['qty_text'], '11 盒');
      expect(milk['unit'], '盒');
      expect(milk['reasons'], [kReasonExpired, kReasonSoon, kReasonLowStock]);
      expect(milk['reason_labels'], ['已过期', '即将过期', '库存不足']);
      expect(milk['item_ids'], ['p1', 'p2']);
      expect(milk['source_count'], 2);
      expect(milk['max_risk'], 92);

      final egg = suggestions.firstWhere((s) => s['normalized_name'] == '鸡蛋');
      expect(egg['suggested_qty'], 14); // 10*2-6
      expect(egg['qty_text'], '14 个');
      expect(egg['reasons'], [kReasonLowStock]);
      expect(egg['max_risk'], 5);
      expect(egg['item_ids'], ['p4']);

      final bread = suggestions.firstWhere((s) => s['normalized_name'] == '面包');
      expect(bread['suggested_qty'], 1);
      expect(bread['qty_text'], '1 个');
      expect(bread['reasons'], [kReasonSoon]);
      expect(bread['max_risk'], 65);

      // 全角/大小写/空白归一后合并：'ＭＩＬＫ' 与 ' milk ' → 'milk'
      final milkLat = suggestions.firstWhere(
        (s) => s['normalized_name'] == 'milk',
      );
      expect(milkLat['name'], 'ＭＩＬＫ');
      // (2*2-1)=3 + (1*2-0.5)=1.5 → 4.5；qty 无单位 → unit null
      expect(milkLat['suggested_qty'], 4.5);
      expect(milkLat['qty_text'], '4.5');
      expect(milkLat['unit'], isNull);
      expect(milkLat['reasons'], [kReasonLowStock]);
      expect(milkLat['source_count'], 2);
      expect(milkLat['item_ids'], ['p7', 'p8']);
    });

    test('空列表 / 无风险食材 → 无建议；today 非法回退当前北京时间', () {
      final empty = computeKitchenInsights(const [], today: _today);
      expect(empty['summary'], {
        'total': 0,
        'expired': 0,
        'soon': 0,
        'low_stock': 0,
      });
      expect(empty['shopping_suggestions'], isEmpty);

      final calm = computeKitchenInsights([
        _row('a', '盐', qty: '500g', minQty: 0, expiry: '2027-06-01'),
        _row('b', '糖', qty: '1kg', minQty: 0, expiry: null),
      ], today: _today);
      expect(calm['shopping_suggestions'], isEmpty);
      expect((calm['summary'] as Map)['total'], 2);

      final bad = computeKitchenInsights(const [], today: '2026-13-40');
      expect(bad['today'], matches(RegExp(r'^\d{4}-\d{2}-\d{2}$')));
    });

    test('isPantryRowDeleted：deleted_at 非空视为已删除', () {
      expect(isPantryRowDeleted({'deleted_at': null}), isFalse);
      expect(isPantryRowDeleted({'deleted_at': ''}), isFalse);
      expect(isPantryRowDeleted({'deleted_at': '  '}), isFalse);
      expect(isPantryRowDeleted(const <String, dynamic>{}), isFalse);
      expect(
        isPantryRowDeleted({'deleted_at': '2026-12-19T10:00:00.000Z'}),
        isTrue,
      );
    });
  });

  group('kitchen.dart 集成', () {
    test('buildPantryItemBody：可选 minQty 规整，旧调用不带 min_qty 键', () {
      final old = buildPantryItemBody(name: '番茄', qty: '2个');
      expect(old.containsKey('min_qty'), isFalse);
      expect(old['name'], '番茄');

      final withMin = buildPantryItemBody(name: '牛奶', qty: '2盒', minQty: '3');
      expect(withMin['min_qty'], 3);

      final zero = buildPantryItemBody(name: '盐', minQty: -5);
      expect(zero['min_qty'], 0);

      final decimal = buildPantryItemBody(name: '糖', minQty: 1.5);
      expect(decimal['min_qty'], 1.5);
    });
  });

  // ===========================================================================
  // 页面
  // ===========================================================================
  group('PantryInsightsPage', () {
    testWidgets('加载骨架 → 汇总卡 / 分组 / 风险条 / 建议采购清单，软删排除', (tester) async {
      final state = _FakeAppState(pantry: _sample);
      // 需要一屏容纳全部懒加载分组与建议卡片
      await _pumpInsights(tester, state, size: const Size(420, 3200));

      // 首帧：加载骨架
      expect(
        find.byKey(const ValueKey('pantry-insights-loading')),
        findsOneWidget,
      );

      await tester.pump();
      expect(
        find.byKey(const ValueKey('pantry-insights-loading')),
        findsNothing,
      );
      expect(
        find.byKey(const ValueKey('pantry-insights-summary')),
        findsOneWidget,
      );

      // 汇总：total 6（软删的 gone 被排除）、expired 1、soon 2、low_stock 3
      expect(find.text('6'), findsWidgets);
      expect(
        find.text('统计日 2026-12-20（北京时间）· 临期阈值 3 天以内 · 风险分 0-100'),
        findsOneWidget,
      );
      // 分组标题
      expect(find.text('已过期 · 1'), findsOneWidget);
      expect(find.text('即将过期（3 天内） · 2'), findsOneWidget);
      expect(find.text('低库存 · 1'), findsOneWidget);
      expect(find.text('其他食材 · 2'), findsOneWidget);
      // 软删行不渲染
      expect(
        find.byKey(const ValueKey('pantry-insight-item-gone')),
        findsNothing,
      );
      expect(find.text('已删除食材'), findsNothing);
      // 低库存分组只含非临期项（鸡蛋）；牛奶在临期/过期分组，不重复
      expect(
        find.byKey(const ValueKey('pantry-insight-item-milk-a')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('pantry-insight-item-milk-b')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('pantry-insight-item-egg')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('pantry-insight-item-salt')),
        findsOneWidget,
      );

      // 风险条数值：过期(2 天) 92/100，临期(1 天) 75/100，无到期 5/100
      final barB = tester.widget<LinearProgressIndicator>(
        find.byKey(const ValueKey('pantry-risk-bar-milk-b')),
      );
      expect(barB.value, closeTo(0.92, 1e-9));
      final barA = tester.widget<LinearProgressIndicator>(
        find.byKey(const ValueKey('pantry-risk-bar-milk-a')),
      );
      expect(barA.value, closeTo(0.75, 1e-9));
      final barEgg = tester.widget<LinearProgressIndicator>(
        find.byKey(const ValueKey('pantry-risk-bar-egg')),
      );
      expect(barEgg.value, closeTo(0.05, 1e-9));

      // 建议采购：牛奶 11 盒（已过期+即将过期+库存不足）、鸡蛋 14 个、面包 1 个
      expect(
        find.byKey(const ValueKey('pantry-suggestion-牛奶')),
        findsOneWidget,
      );
      expect(find.text('建议采购 11 盒'), findsOneWidget);
      expect(find.text('建议采购 14 个'), findsOneWidget);
      expect(find.text('建议采购 1 个'), findsOneWidget);
      expect(find.text('3 项'), findsOneWidget);
      // 原因标签（牛奶卡片同时有三种原因）
      expect(find.text('已过期'), findsWidgets);
      expect(find.text('即将过期'), findsWidgets);
      expect(find.text('库存不足'), findsWidgets);
      expect(
        find.byKey(const ValueKey('pantry-suggestion-add-牛奶')),
        findsOneWidget,
      );
      expect(find.text('加入购物清单'), findsNWidgets(3));

      expect(tester.takeException(), isNull);
      await _unmount(tester);
    });

    testWidgets('点击「加入购物清单」：调用现有 addShoppingItem、SnackBar 提示、按钮变已加入', (
      tester,
    ) async {
      final state = _FakeAppState(pantry: _sample);
      await _pumpInsights(tester, state, size: const Size(420, 1600));
      await tester.pump();

      final addMilk = find.byKey(const ValueKey('pantry-suggestion-add-牛奶'));
      await tester.ensureVisible(addMilk);
      await tester.pump();
      await tester.tap(addMilk);
      await tester.pump(); // 执行异步 add
      await tester.pump(); // SnackBar 入场

      expect(state.addShoppingCalls, [('牛奶', '11 盒')]);
      expect(find.text('已将「牛奶 11 盒」加入购物清单'), findsOneWidget);
      // 按钮置为已加入且禁用（同一次访问内不重复添加）
      final button = tester.widget<FilledButton>(addMilk);
      expect(button.onPressed, isNull);
      expect(find.text('已加入'), findsOneWidget);
      expect(state.addShoppingCalls.length, 1);

      // 其他建议不受影响
      await tester.tap(find.byKey(const ValueKey('pantry-suggestion-add-鸡蛋')));
      await tester.pump();
      await tester.pump();
      expect(state.addShoppingCalls, [('牛奶', '11 盒'), ('鸡蛋', '14 个')]);
      await _unmount(tester);
    });

    testWidgets('addShoppingItem 抛错：SnackBar 提示失败，按钮仍可重试', (tester) async {
      final state = _FakeAppState(pantry: _sample);
      state.addShoppingError = Exception('磁盘已满');
      await _pumpInsights(tester, state, size: const Size(420, 1600));
      await tester.pump();

      final addMilk = find.byKey(const ValueKey('pantry-suggestion-add-牛奶'));
      await tester.ensureVisible(addMilk);
      await tester.pump();
      await tester.tap(addMilk);
      await tester.pump();
      await tester.pump();

      expect(find.text('加入购物清单失败：磁盘已满'), findsOneWidget);
      final button = tester.widget<FilledButton>(addMilk);
      expect(button.onPressed, isNotNull);
      expect(find.text('已加入'), findsNothing);
      await _unmount(tester);
    });

    testWidgets('空态：无库存食材只显示空态卡片，不渲染分组与建议区', (tester) async {
      final state = _FakeAppState();
      await _pumpInsights(tester, state, size: const Size(420, 1600));
      await tester.pump();

      expect(
        find.byKey(const ValueKey('pantry-insights-empty')),
        findsOneWidget,
      );
      expect(find.text('还没有库存食材'), findsOneWidget);
      expect(find.text('返回库存'), findsOneWidget);
      // 设计：无任何食材时提前返回空态卡片，不再渲染「建议采购清单」空提示
      expect(find.text('建议采购清单'), findsNothing);
      expect(
        find.byKey(const ValueKey('pantry-insights-suggestions-empty')),
        findsNothing,
      );
      expect(find.text('暂无需要采购的食材。'), findsNothing);
      expect(find.byKey(const ValueKey('pantry-insights-all-good')), findsNothing);
      expect(tester.takeException(), isNull);
      await _unmount(tester);
    });

    testWidgets('全部新鲜且库存充足：显示状态良好卡片', (tester) async {
      final state = _FakeAppState(
        pantry: [
          _row('salt', '盐', qty: '500g', minQty: 0, expiry: '2027-06-01'),
          _row('sugar', '糖', qty: '1kg', minQty: 0, expiry: null),
        ],
      );
      await _pumpInsights(tester, state);
      await tester.pump();

      expect(
        find.byKey(const ValueKey('pantry-insights-all-good')),
        findsOneWidget,
      );
      expect(find.text('库存状态良好：没有过期、临期或低库存的食材。'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('pantry-insights-suggestions-empty')),
        findsOneWidget,
      );
      expect(find.text('加入购物清单'), findsNothing);
      await _unmount(tester);
    });

    testWidgets('窄屏 320 宽：不溢出，可滚动并加入购物清单', (tester) async {
      final state = _FakeAppState(pantry: _sample);
      await _pumpInsights(tester, state, size: const Size(320, 640));
      await tester.pump();
      expect(tester.takeException(), isNull);

      final list = find.byKey(const ValueKey('pantry-insights-list'));
      expect(list, findsOneWidget);
      final addMilk = find.byKey(const ValueKey('pantry-suggestion-add-牛奶'));
      await tester.scrollUntilVisible(
        addMilk,
        240,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(addMilk, findsOneWidget);

      await tester.tap(addMilk);
      await tester.pump();
      await tester.pump();
      expect(state.addShoppingCalls, [('牛奶', '11 盒')]);
      expect(tester.takeException(), isNull);

      // 滚到底部，其他食材分组也应正常布局
      await tester.scrollUntilVisible(
        find.byKey(const ValueKey('pantry-insight-item-salt')),
        240,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      await _unmount(tester);
    });
  });

  group('KitchenPage 入口', () {
    testWidgets('AppBar 有 kitchen_insights_entry，点击打开 PantryInsightsPage', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(420, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final state = _FakeAppState(pantry: _sample);
      await tester.pumpWidget(MaterialApp(home: KitchenPage(state: state)));
      await tester.pumpAndSettle();

      final entry = find.byKey(const ValueKey('kitchen_insights_entry'));
      expect(entry, findsOneWidget);
      await tester.tap(entry);
      await tester.pumpAndSettle();

      expect(find.byType(PantryInsightsPage), findsOneWidget);
      expect(find.text('库存预警'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('pantry-insights-summary')),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await _unmount(tester);
    });

    testWidgets('食材表单出现「最低库存」输入框；编辑回填并随保存提交 min_qty', (tester) async {
      tester.view.physicalSize = const Size(420, 1400);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final state = _FakeAppState(
        pantry: [
          _row('milk-a', '牛奶', qty: '2盒', minQty: 5, expiry: '2026-12-21'),
        ],
      );
      await tester.pumpWidget(MaterialApp(home: KitchenPage(state: state)));
      await tester.pumpAndSettle();

      // 点开已有食材的编辑表单
      await tester.tap(find.byKey(const ValueKey('pantry-item-milk-a')));
      await tester.pumpAndSettle();
      final minField = find.byKey(const ValueKey('pantry-min-qty'));
      expect(minField, findsOneWidget);
      final field = tester.widget<TextFormField>(minField);
      expect(field.controller?.text, '5');

      // 非法阈值被校验拦截，不保存
      await tester.enterText(minField, 'abc');
      await tester.tap(find.byKey(const ValueKey('pantry-save')));
      await tester.pumpAndSettle();
      expect(find.text('请输入大于 0 的数字（可留空）'), findsOneWidget);
      expect(state.savedPantry, isEmpty);

      // 改为合法值并保存
      await tester.enterText(minField, '3.5');
      await tester.tap(find.byKey(const ValueKey('pantry-save')));
      await tester.pumpAndSettle();
      expect(state.savedPantry.length, 1);
      final sent = state.savedPantry.single;
      expect(sent['min_qty'], 3.5);
      expect(sent['id'], 'milk-a');
      await _unmount(tester);
    });
  });
}
