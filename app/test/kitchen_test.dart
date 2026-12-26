import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image_picker/image_picker.dart';
import 'package:lifeos_app/pages/kitchen_page.dart';
import 'package:lifeos_app/services/api_client.dart';
import 'package:lifeos_app/services/app_state.dart';
import 'package:lifeos_app/utils/kitchen.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'ai_boundary_test_helpers.dart';

// -----------------------------------------------------------------------------
// 假 AppState：只记录调用并更新内存列表，不触发任何网络/SharedPreferences 请求。
// -----------------------------------------------------------------------------

class _FakeAppState extends AppState {
  _FakeAppState({
    List<Map<String, dynamic>>? pantry,
    List<Map<String, dynamic>>? recipesInit,
    List<Map<String, dynamic>>? meals,
  }) {
    pantryItems = pantry ?? [];
    recipes = recipesInit ?? [];
    mealPlans = meals ?? [];
  }

  final List<Map<String, dynamic>> savedPantry = [];
  final List<Map<String, dynamic>> savedRecipes = [];
  final List<Map<String, dynamic>> savedMeals = [];
  final List<String> deletedPantry = [];
  final List<String> deletedRecipes = [];
  final List<String> deletedMeals = [];
  final List<List<Map<String, dynamic>>> pantryBatches = [];
  final List<String> analyzedRecipes = [];
  final List<String> addShoppingRecipes = [];
  int syncCalls = 0;

  Map<String, dynamic> analyzeResult = <String, dynamic>{
    'missing': <dynamic>[],
  };
  Map<String, dynamic> addShoppingResult = <String, dynamic>{
    'added': <dynamic>[],
    'skipped': <dynamic>[],
  };
  Object? analyzeError;

  @override
  Future<void> syncAll() async {
    syncCalls++;
  }

  @override
  Future<void> savePantryItem(Map<String, dynamic> item, {num? minQty}) async {
    savedPantry.add(Map<String, dynamic>.from(item)); // 页面原样提交的请求体（未生成 id）
    final row = Map<String, dynamic>.from(item);
    row['id'] ??= 'pantry-${pantryItems.length + 1}';
    pantryItems = [
      row,
      ...pantryItems.where((e) => e['id']?.toString() != row['id']),
    ];
    notifyListeners();
  }

  @override
  Future<void> saveRecipe(Map<String, dynamic> item) async {
    savedRecipes.add(Map<String, dynamic>.from(item)); // 页面原样提交的请求体（未生成 id）
    final row = Map<String, dynamic>.from(item);
    row['id'] ??= 'recipe-${recipes.length + 1}';
    recipes = [row, ...recipes.where((e) => e['id']?.toString() != row['id'])];
    notifyListeners();
  }

  @override
  Future<void> saveMealPlan(Map<String, dynamic> item) async {
    savedMeals.add(Map<String, dynamic>.from(item)); // 页面原样提交的请求体（未生成 id）
    final row = Map<String, dynamic>.from(item);
    row['id'] ??= 'meal-${mealPlans.length + 1}';
    mealPlans = [
      row,
      ...mealPlans.where((e) => e['id']?.toString() != row['id']),
    ];
    notifyListeners();
  }

  @override
  Future<void> deletePantryItem(String id) async {
    deletedPantry.add(id);
    pantryItems = pantryItems.where((e) => e['id']?.toString() != id).toList();
    notifyListeners();
  }

  @override
  Future<void> deleteRecipe(String id) async {
    deletedRecipes.add(id);
    recipes = recipes.where((e) => e['id']?.toString() != id).toList();
    notifyListeners();
  }

  @override
  Future<void> deleteMealPlan(String id) async {
    deletedMeals.add(id);
    mealPlans = mealPlans.where((e) => e['id']?.toString() != id).toList();
    notifyListeners();
  }

  @override
  Future<Map<String, dynamic>> analyzeRecipeMissing(
    String recipeId, {
    bool useAi = true,
  }) async {
    analyzedRecipes.add(recipeId);
    if (analyzeError != null) throw analyzeError!;
    return analyzeResult;
  }

  @override
  Future<Map<String, dynamic>> addRecipeMissingToShopping(
    String recipeId, {
    List<Map<String, dynamic>>? items,
    bool useAi = true,
  }) async {
    addShoppingRecipes.add(recipeId);
    return addShoppingResult;
  }

  @override
  Future<Map<String, dynamic>> addPantryItemsBatch(
    List<Map<String, dynamic>> items,
  ) async {
    final copy = [for (final e in items) Map<String, dynamic>.from(e)];
    pantryBatches.add(copy);
    final added = <Map<String, dynamic>>[];
    for (final e in copy) {
      final row = Map<String, dynamic>.from(e);
      row['id'] ??= 'pantry-${pantryItems.length + added.length + 1}';
      added.add(row);
    }
    pantryItems = [...added, ...pantryItems];
    notifyListeners();
    return <String, dynamic>{'added': added.length, 'items': added};
  }
}

// -----------------------------------------------------------------------------
// widget 测试辅助
// -----------------------------------------------------------------------------

Future<void> _pumpKitchen(
  WidgetTester tester,
  _FakeAppState state, {
  KitchenImagePicker? picker,
  KitchenRecognizer? recognizer,
}) async {
  tester.view.physicalSize = const Size(1080, 2340);
  tester.view.devicePixelRatio = 2.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      home: KitchenPage(
        state: state,
        picker: picker,
        recognizer: recognizer,
        // 识图前会做本机 OCR 预检：注入可上传的食材清单文字，不依赖真实 ML Kit。
        preprocessService: allowedVisionPreprocess('鸡蛋 2 盒 牛奶 1 瓶 番茄 3 个'),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

/// 卸载页面并让 SnackBar 等计时器随 ScaffoldMessenger 一起释放，避免 pending timer。
Future<void> _unmount(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(seconds: 6));
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  // ===========================================================================
  // 纯函数
  // ===========================================================================
  group('厨房纯函数', () {
    test('日期格式化与解析：容忍尾部时间、拒绝非法日期', () {
      expect(formatDate(DateTime(2026, 1, 5, 23, 59)), '2026-01-05');
      expect(formatDate(DateTime(2026, 12, 31)), '2026-12-31');
      final d = parseDateText('2026-01-05T12:30:00Z');
      expect(d, DateTime(2026, 1, 5));
      expect(parseDateText('2026-02-30'), isNull);
      expect(parseDateText('2026-13-01'), isNull);
      expect(parseDateText('   '), isNull);
      expect(parseDateText(null), isNull);
      expect(dateOnly(DateTime(2026, 7, 9, 18, 45)), DateTime(2026, 7, 9));
      expect(monthDayLabel(DateTime(2026, 3, 4)), '03-04');
    });

    test('相对日期称呼与未来 N 天（跨月/跨年）', () {
      final now = DateTime(2026, 12, 30, 22, 10);
      expect(dayShortLabel(DateTime(2026, 12, 30, 1), now), '今天');
      expect(dayShortLabel(DateTime(2026, 12, 31, 23), now), '明天');
      expect(dayShortLabel(DateTime(2026, 12, 29), now), '昨天');
      expect(
        dayShortLabel(DateTime(2027, 1, 2), now),
        weekdayLabel(now.add(const Duration(days: 3))),
      );
      expect(weekdayLabel(DateTime(2026, 12, 21)), '周一');
      expect(weekdayLabel(DateTime(2026, 12, 27)), '周日');
      final days = nextDays(now);
      expect(days, hasLength(7));
      expect(days.first, DateTime(2026, 12, 30));
      expect(days.last, DateTime(2027, 1, 5));
      expect(nextDays(now, 3).map(monthDayLabel).toList(), [
        '12-30',
        '12-31',
        '01-01',
      ]);
      expect(nextDays(now, 0), isEmpty);
      expect(nextDays(now, -2), isEmpty);
    });

    test('库存到期状态：过期/3 天内临期/正常/未填 的边界', () {
      final now = DateTime(2026, 12, 20, 15, 30);
      expect(pantryDaysLeft('2026-12-19', now: now), -1);
      expect(pantryDaysLeft('2026-12-18', now: now), -2);
      expect(pantryDaysLeft('2026-12-20', now: now), 0);
      expect(pantryDaysLeft('2026-12-23', now: now), 3);
      expect(pantryDaysLeft('2026-12-24', now: now), 4);
      expect(pantryDaysLeft(null, now: now), isNull);
      expect(pantryDaysLeft('not-a-date', now: now), isNull);
      expect(pantryStatus('2026-12-19', now: now), 'expired');
      expect(pantryStatus('2026-12-20', now: now), 'soon');
      expect(pantryStatus('2026-12-23', now: now), 'soon');
      expect(pantryStatus('2026-12-24', now: now), 'ok');
      expect(pantryStatus('', now: now), 'none');
      expect(pantryStatusLabel('2026-12-18', now: now), '已过期 2 天');
      expect(pantryStatusLabel('2026-12-19', now: now), '已过期 1 天');
      expect(pantryStatusLabel('2026-12-20', now: now), '今天到期');
      expect(pantryStatusLabel('2026-12-22', now: now), '2 天后到期');
      expect(pantryStatusLabel(null, now: now), '未填到期');
    });

    test('餐次中文名与排序权重', () {
      expect(mealTypeLabel('breakfast'), '早餐');
      expect(mealTypeLabel('lunch'), '午餐');
      expect(mealTypeLabel('dinner'), '晚餐');
      expect(mealTypeLabel(' snack '), '其他');
      expect(mealTypeLabel(null), '其他');
      expect(mealTypeOrder('breakfast'), 0);
      expect(mealTypeOrder('lunch'), 1);
      expect(mealTypeOrder('dinner'), 2);
      expect(mealTypeOrder('other'), 3);
      expect(mealTypeOrder(null), 3);
      expect(kMealTypes, ['breakfast', 'lunch', 'dinner']);
    });

    test('parseIngredientsJson 容错：字符串/Map/非法 JSON/空名称', () {
      final fromString = parseIngredientsJson(
        jsonEncode([
          {'name': ' 番茄 ', 'qty': '2个'},
          '盐',
          {'name': '', 'qty': '1'},
          {'name': '鸡蛋'},
        ]),
      );
      expect(fromString, [
        {'name': '番茄', 'qty': '2个'},
        {'name': '盐', 'qty': ''},
        {'name': '鸡蛋', 'qty': ''},
      ]);
      expect(parseIngredientsJson('not json'), isEmpty);
      expect(parseIngredientsJson('{"name":"x"}'), isEmpty);
      expect(parseIngredientsJson(''), isEmpty);
      expect(parseIngredientsJson(null), isEmpty);
      expect(
        parseIngredientsJson([
          123,
          {'name': ' 葱 ', 'qty': 3},
        ]),
        [
          {'name': '葱', 'qty': '3'},
        ],
      );
    });

    test('encodeIngredients 去空行与首尾空白；formatIngredient 拼接数量', () {
      final raw = encodeIngredients([
        {'name': ' 番茄 ', 'qty': ' 2个 '},
        {'name': '  ', 'qty': '1'},
        {'name': '盐', 'qty': ''},
      ]);
      expect(raw, '[{"name":"番茄","qty":"2个"},{"name":"盐","qty":""}]');
      expect(decodeIngredientNames(raw), ['番茄', '盐']);
      expect(formatIngredient({'name': '番茄', 'qty': '2个'}), '番茄 2个');
      expect(formatIngredient({'name': '盐', 'qty': ' '}), '盐');
    });

    test('missingViaLabel：四种匹配方式说明与未知回退', () {
      expect(missingViaLabel('exact'), '同名匹配');
      expect(missingViaLabel('alias'), '别名匹配');
      expect(missingViaLabel('contains'), '名称包含');
      expect(missingViaLabel('ai'), 'AI 同义匹配');
      expect(missingViaLabel(' exact '), '同名匹配');
      expect(missingViaLabel('unknown'), '');
      expect(missingViaLabel(null), '');
    });

    test('buildPantryItemBody：trim、空串转 null、仅编辑时带 id', () {
      final body = buildPantryItemBody(
        name: ' 番茄 ',
        qty: '  ',
        category: '蔬菜',
        expiryDate: '',
        location: ' 冷藏 ',
        note: null,
      );
      expect(body, {
        'name': '番茄',
        'qty': null,
        'category': '蔬菜',
        'expiry_date': null,
        'location': '冷藏',
        'note': null,
      });
      expect(body.containsKey('id'), isFalse);
      final edit = buildPantryItemBody(
        id: ' p1 ',
        name: '牛奶',
        qty: '1盒',
        expiryDate: '2026-12-25',
      );
      expect(edit['id'], 'p1');
      expect(edit['qty'], '1盒');
      expect(edit['expiry_date'], '2026-12-25');
      expect(edit['category'], isNull);
    });

    test('buildRecipeBody：ingredients_json 紧凑 JSON 与 is_favorite 1/0', () {
      final body = buildRecipeBody(
        name: ' 番茄炒蛋 ',
        category: ' 家常菜 ',
        ingredients: [
          {'name': '番茄', 'qty': '2个'},
          {'name': '', 'qty': 'x'},
          {'name': '鸡蛋', 'qty': '3个'},
        ],
        steps: ' 番茄切块\n\n鸡蛋打散 ',
        notes: '  ',
      );
      expect(body.containsKey('id'), isFalse);
      expect(body['name'], '番茄炒蛋');
      expect(body['category'], '家常菜');
      expect(body['steps'], '番茄切块\n\n鸡蛋打散');
      expect(body['notes'], isNull);
      expect(body['is_favorite'], 0);
      expect(parseIngredientsJson(body['ingredients_json']), [
        {'name': '番茄', 'qty': '2个'},
        {'name': '鸡蛋', 'qty': '3个'},
      ]);
      final fav = buildRecipeBody(id: 'r1', name: '白粥', isFavorite: true);
      expect(fav['id'], 'r1');
      expect(fav['is_favorite'], 1);
      expect(fav['ingredients_json'], '[]');
      expect(fav['steps'], isNull);
    });

    test('buildMealPlanBody：日期规范、非法餐次回退 dinner、空关联转 null', () {
      final body = buildMealPlanBody(
        planDate: DateTime(2026, 3, 5, 19, 30),
        mealType: 'lunch',
        title: ' 番茄炒蛋 ',
        recipeId: '  ',
        notes: '',
      );
      expect(body, {
        'plan_date': '2026-03-05',
        'meal_type': 'lunch',
        'title': '番茄炒蛋',
        'recipe_id': null,
        'notes': null,
      });
      expect(body.containsKey('id'), isFalse);
      final fallback = buildMealPlanBody(
        id: 'm1',
        planDate: DateTime(2026, 12, 31),
        mealType: 'midnight-snack',
        title: '夜宵',
        recipeId: 'r9',
        notes: '少吃',
      );
      expect(fallback['id'], 'm1');
      expect(fallback['meal_type'], 'dinner');
      expect(fallback['plan_date'], '2026-12-31');
      expect(fallback['recipe_id'], 'r9');
      expect(fallback['notes'], '少吃');
    });

    test('parseMissingResult：已有/缺料/via/warnings/ai_used 与完整结果', () {
      final info = parseMissingResult({
        'ingredients': [
          {
            'name': '番茄',
            'qty': '2个',
            'in_pantry': true,
            'matched': '番茄',
            'via': 'exact',
          },
          {
            'name': '鸡蛋',
            'qty': '3个',
            'in_pantry': true,
            'matched': '土鸡蛋',
            'via': 'alias',
          },
          {'name': '葱花', 'qty': '少许', 'in_pantry': false},
        ],
        'missing': [
          {'name': '葱花', 'qty': '少许'},
        ],
        'warnings': ['未配置大模型，已回退本地匹配', '', 123],
        'ai_used': true,
      });
      expect(info.have.map((e) => e['name']), ['番茄', '鸡蛋']);
      expect(info.have[1]['matched'], '土鸡蛋');
      expect(info.have[1]['via'], 'alias');
      expect(info.missing, [
        {'name': '葱花', 'qty': '少许'},
      ]);
      expect(info.warnings, ['未配置大模型，已回退本地匹配']);
      expect(info.aiUsed, isTrue);
      expect(info.complete, isFalse);

      final complete = parseMissingResult({
        'ingredients': [
          {'name': '大米', 'in_pantry': true},
        ],
        'missing': <dynamic>[],
        'ai_used': false,
      });
      expect(complete.have, hasLength(1));
      expect(complete.missing, isEmpty);
      expect(complete.complete, isTrue);
      expect(complete.warnings, isEmpty);
      expect(complete.aiUsed, isFalse);
    });

    test('parseMissingResult：missing 缺失时由未命中 ingredients 兜底推导', () {
      final info = parseMissingResult({
        'ingredients': [
          {'name': 'A', 'in_pantry': true},
          {'name': 'B', 'in_pantry': false, 'qty': '1'},
          {'name': 'C'},
        ],
      });
      expect(info.have.map((e) => e['name']), ['A']);
      expect(info.missing.map((e) => e['name']), ['B', 'C']);
      expect(info.complete, isFalse);
      expect(info.warnings, isEmpty);
      expect(info.aiUsed, isFalse);
      final empty = parseMissingResult(<String, dynamic>{});
      expect(empty.have, isEmpty);
      expect(empty.missing, isEmpty);
      expect(empty.complete, isTrue);
    });

    test('kitchenMapList：非列表/混杂元素容错并复制 Map', () {
      expect(kitchenMapList(null), isEmpty);
      expect(kitchenMapList('abc'), isEmpty);
      expect(kitchenMapList({'a': 1}), isEmpty);
      final src = [
        1,
        {'a': 1},
        'x',
        {'b': '2'},
      ];
      final out = kitchenMapList(src);
      expect(out, [
        {'a': 1},
        {'b': '2'},
      ]);
      out.first['a'] = 99;
      expect((src[1] as Map)['a'], 1);
    });
  });

  // ===========================================================================
  // widget
  // ===========================================================================
  group('厨房页面', () {
    testWidgets('库存空态 → 添加食材（含分类/位置）→ 列表展示', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final state = _FakeAppState();
      addTearDown(state.dispose);
      await _pumpKitchen(tester, state);

      expect(find.text('冰箱还是空的'), findsOneWidget);
      expect(find.text('添加第一件食材'), findsOneWidget);
      expect(find.text('共 1 件 · 临期 0 件 · 已过期 0 件'), findsNothing);

      await tester.tap(find.byKey(const ValueKey('pantry-add')));
      await tester.pumpAndSettle();
      expect(find.text('添加食材'), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('pantry-name')), ' 番茄 ');
      await tester.enterText(find.byKey(const ValueKey('pantry-qty')), '2个');
      await _tapVisible(tester, find.byKey(const ValueKey('pantry-category')));
      await tester.tap(find.byKey(const ValueKey('app-dropdown-option-蔬菜')));
      await tester.pumpAndSettle();
      await _tapVisible(tester, find.byKey(const ValueKey('pantry-location')));
      await tester.tap(find.byKey(const ValueKey('app-dropdown-option-冷藏')));
      await tester.pumpAndSettle();
      await _tapVisible(tester, find.byKey(const ValueKey('pantry-save')));

      expect(state.savedPantry, hasLength(1));
      final body = state.savedPantry.single;
      expect(body['name'], '番茄');
      expect(body['qty'], '2个');
      expect(body['category'], '蔬菜');
      expect(body['location'], '冷藏');
      expect(body['expiry_date'], isNull);
      expect(body.containsKey('id'), isFalse);
      expect(find.text('添加食材'), findsNothing);
      expect(
        find.byKey(const ValueKey('pantry-item-pantry-1')),
        findsOneWidget,
      );
      expect(find.text('番茄'), findsOneWidget);
      expect(find.text('未填到期'), findsOneWidget);
      expect(find.text('共 1 件 · 临期 0 件 · 已过期 0 件'), findsOneWidget);
      expect(find.text('其他'), findsOneWidget);
      expect(find.text('已过期'), findsNothing);
      await _unmount(tester);
    });

    testWidgets('库存按过期状态分组排序，菜单删除前二次确认', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final today = dateOnly(DateTime.now());
      final state = _FakeAppState(
        pantry: [
          {
            'id': 'p1',
            'name': '牛奶',
            'qty': '1盒',
            'expiry_date': formatDate(
              DateTime(today.year, today.month, today.day - 1),
            ),
          },
          {
            'id': 'p2',
            'name': '酸奶',
            'expiry_date': formatDate(
              DateTime(today.year, today.month, today.day + 1),
            ),
            'location': '冷藏',
          },
          {
            'id': 'p3',
            'name': '大米',
            'expiry_date': formatDate(
              DateTime(today.year, today.month, today.day + 10),
            ),
          },
          {'id': 'p4', 'name': '盐'},
        ],
      );
      addTearDown(state.dispose);
      await _pumpKitchen(tester, state);

      expect(find.text('共 4 件 · 临期 1 件 · 已过期 1 件'), findsOneWidget);
      expect(find.text('已过期 1 天'), findsOneWidget);
      expect(find.text('1 天后到期'), findsOneWidget);
      expect(find.text('10 天后到期'), findsOneWidget);
      expect(find.text('未填到期'), findsOneWidget);
      // 分组标题（徽标文案与标题文案不同）
      expect(find.text('已过期'), findsOneWidget);
      expect(find.text('3 天内到期'), findsOneWidget);
      expect(find.text('其他'), findsOneWidget);
      // 顺序：过期 → 临期 → 其他
      final yMilk = tester.getTopLeft(find.text('牛奶')).dy;
      final yYogurt = tester.getTopLeft(find.text('酸奶')).dy;
      final yRice = tester.getTopLeft(find.text('大米')).dy;
      final ySalt = tester.getTopLeft(find.text('盐')).dy;
      expect(yMilk < yYogurt, isTrue);
      expect(yYogurt < yRice, isTrue);
      expect(yRice < ySalt, isTrue);
      // 卡片副标题是「分类 · 位置」合并文本：酸奶（无分类、位置冷藏）只显示「冷藏」
      expect(find.text('冷藏'), findsOneWidget);

      // 菜单 → 删除 → 取消不生效
      await tester.tap(find.byKey(const ValueKey('pantry-menu-p4')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除').last);
      await tester.pumpAndSettle();
      expect(find.text('删除食材'), findsOneWidget);
      await tester.tap(find.text('取消').last);
      await tester.pumpAndSettle();
      expect(state.deletedPantry, isEmpty);
      expect(find.byKey(const ValueKey('pantry-item-p4')), findsOneWidget);

      // 再次删除并确认
      await tester.tap(find.byKey(const ValueKey('pantry-menu-p4')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('删除').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('confirm-delete-ok')));
      await tester.pumpAndSettle();
      expect(state.deletedPantry, ['p4']);
      expect(find.byKey(const ValueKey('pantry-item-p4')), findsNothing);
      expect(find.text('盐'), findsNothing);
      expect(find.text('共 3 件 · 临期 1 件 · 已过期 1 件'), findsOneWidget);
      await _unmount(tester);
    });

    testWidgets('菜谱：卡片展示食材/步数，收藏切换，新建菜谱（多行食材）', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final state = _FakeAppState(
        recipesInit: [
          {
            'id': 'r1',
            'name': '番茄炒蛋',
            'category': '家常菜',
            'ingredients_json': jsonEncode([
              {'name': '番茄', 'qty': '2个'},
              {'name': '鸡蛋', 'qty': '3个'},
            ]),
            'steps': '番茄切块\n鸡蛋打散',
            'is_favorite': 0,
          },
        ],
      );
      addTearDown(state.dispose);
      await _pumpKitchen(tester, state);
      await tester.tap(find.text('菜谱'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('recipe-card-r1')), findsOneWidget);
      expect(find.text('食材 2 种 · 2 步'), findsOneWidget);
      expect(find.text('做法：番茄切块'), findsOneWidget);
      expect(find.byIcon(Icons.star_border_rounded), findsOneWidget);

      // 收藏
      await tester.tap(find.byKey(const ValueKey('recipe-fav-r1')));
      await tester.pumpAndSettle();
      expect(state.savedRecipes, hasLength(1));
      expect(state.savedRecipes.single['id'], 'r1');
      expect(state.savedRecipes.single['is_favorite'], 1);
      expect(find.byIcon(Icons.star_rounded), findsOneWidget);
      // 取消收藏
      await tester.tap(find.byKey(const ValueKey('recipe-fav-r1')));
      await tester.pumpAndSettle();
      expect(state.savedRecipes.last['is_favorite'], 0);
      expect(find.byIcon(Icons.star_border_rounded), findsOneWidget);

      // 新建菜谱：两行食材，其中一行备注
      await tester.tap(find.byKey(const ValueKey('recipe-add')));
      await tester.pumpAndSettle();
      expect(find.text('新建菜谱'), findsWidgets);
      await tester.enterText(
        find.byKey(const ValueKey('recipe-name')),
        ' 青椒肉丝 ',
      );
      await tester.enterText(
        find.byKey(const ValueKey('recipe-ing-name-0')),
        '青椒',
      );
      await tester.enterText(
        find.byKey(const ValueKey('recipe-ing-qty-0')),
        '2个',
      );
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('recipe-add-ingredient')),
      );
      await tester.enterText(
        find.byKey(const ValueKey('recipe-ing-name-1')),
        '猪肉',
      );
      await tester.enterText(
        find.byKey(const ValueKey('recipe-ing-qty-1')),
        '200g',
      );
      await tester.enterText(
        find.byKey(const ValueKey('recipe-steps')),
        '切丝\n下锅快炒',
      );
      await _tapVisible(tester, find.byKey(const ValueKey('recipe-save')));

      // 2 次收藏切换 + 1 次新建
      expect(state.savedRecipes, hasLength(3));
      final body = state.savedRecipes.last;
      expect(body.containsKey('id'), isFalse);
      expect(body['name'], '青椒肉丝');
      expect(body['is_favorite'], 0);
      expect(body['steps'], '切丝\n下锅快炒');
      final ings = parseIngredientsJson(body['ingredients_json']);
      expect(ings, [
        {'name': '青椒', 'qty': '2个'},
        {'name': '猪肉', 'qty': '200g'},
      ]);
      expect(find.text('青椒肉丝'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('recipe-card-recipe-2')),
        findsOneWidget,
      );
      expect(find.text('食材 2 种 · 2 步'), findsNWidgets(2));
      await _unmount(tester);
    });

    testWidgets('菜谱详情：看缺什么 → 展示已有/缺料与 via 说明 → 把缺料加入购物清单', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final state = _FakeAppState(
        recipesInit: [
          {
            'id': 'r1',
            'name': '番茄炒蛋',
            'ingredients_json': jsonEncode([
              {'name': '番茄', 'qty': '2个'},
              {'name': '鸡蛋', 'qty': '3个'},
              {'name': '葱花', 'qty': '少许'},
            ]),
            'steps': '1. 番茄切块\n2. 鸡蛋打散下锅',
            'notes': '少放盐',
          },
        ],
      );
      state.analyzeResult = {
        'ingredients': [
          {
            'name': '番茄',
            'qty': '2个',
            'in_pantry': true,
            'matched': '番茄',
            'via': 'exact',
          },
          {
            'name': '鸡蛋',
            'qty': '3个',
            'in_pantry': true,
            'matched': '土鸡蛋',
            'via': 'alias',
          },
          {'name': '葱花', 'qty': '少许', 'in_pantry': false},
        ],
        'missing': [
          {'name': '葱花', 'qty': '少许'},
        ],
        'warnings': ['AI 暂不可用，已用本地规则匹配'],
        'ai_used': false,
      };
      state.addShoppingResult = {
        'added': [
          {'title': '葱花', 'qty': '少许'},
        ],
        'skipped': <dynamic>[],
      };
      addTearDown(state.dispose);
      await _pumpKitchen(tester, state);
      await tester.tap(find.text('菜谱'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('recipe-card-r1')));
      await tester.pumpAndSettle();
      expect(find.text('食材清单'), findsOneWidget);
      expect(find.text('番茄 2个'), findsOneWidget);
      expect(find.text('做法步骤'), findsOneWidget);
      // 已有序号前缀的步骤不重复编号
      expect(find.text('番茄切块'), findsOneWidget);
      expect(find.text('鸡蛋打散下锅'), findsOneWidget);
      expect(find.text('少放盐'), findsOneWidget);
      // 分析前不能加购
      final before = tester.widget<FilledButton>(
        find.byKey(const ValueKey('recipe-add-shopping')),
      );
      expect(before.onPressed, isNull);

      await _tapVisible(tester, find.byKey(const ValueKey('recipe-missing')));
      expect(state.analyzedRecipes, ['r1']);
      expect(find.text('已有食材（2）'), findsOneWidget);
      expect(find.text('缺少食材（1）'), findsOneWidget);
      expect(find.textContaining('库存：土鸡蛋'), findsOneWidget);
      expect(find.textContaining('别名匹配'), findsOneWidget);
      expect(find.textContaining('同名匹配'), findsOneWidget);
      // 菜谱配料行 1 处 + 缺料 chip 1 处
      expect(find.text('葱花 少许'), findsNWidgets(2));
      expect(find.text('AI 暂不可用，已用本地规则匹配'), findsOneWidget);
      expect(find.text('材料齐全，可以开做了'), findsNothing);
      expect(find.textContaining('AI 已辅助'), findsNothing);

      final after = tester.widget<FilledButton>(
        find.byKey(const ValueKey('recipe-add-shopping')),
      );
      expect(after.onPressed, isNotNull);
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('recipe-add-shopping')),
      );
      expect(state.addShoppingRecipes, ['r1']);
      expect(find.text('已加入 1 件到购物清单（0 件已在清单里）'), findsOneWidget);
      expect(find.text('已加入购物清单'), findsOneWidget);
      final added = tester.widget<FilledButton>(
        find.byKey(const ValueKey('recipe-add-shopping')),
      );
      expect(added.onPressed, isNull);
      await _unmount(tester);
    });

    testWidgets('菜谱详情：材料齐全时提示可开做，禁用加入购物清单', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final state = _FakeAppState(
        recipesInit: [
          {
            'id': 'r2',
            'name': '白粥',
            'ingredients_json': jsonEncode([
              {'name': '大米', 'qty': '1杯'},
            ]),
            'steps': '煮',
          },
        ],
      );
      state.analyzeResult = {
        'ingredients': [
          {
            'name': '大米',
            'qty': '1杯',
            'in_pantry': true,
            'matched': '大米',
            'via': 'exact',
          },
        ],
        'missing': <dynamic>[],
        'warnings': <dynamic>[],
        'ai_used': true,
      };
      addTearDown(state.dispose);
      await _pumpKitchen(tester, state);
      await tester.tap(find.text('菜谱'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('recipe-card-r2')));
      await tester.pumpAndSettle();
      await _tapVisible(tester, find.byKey(const ValueKey('recipe-missing')));
      expect(find.text('已有食材（1）'), findsOneWidget);
      expect(find.text('缺少食材（0）'), findsOneWidget);
      expect(find.text('材料齐全，可以开做了'), findsOneWidget);
      expect(find.text('AI 已辅助归一食材名称'), findsOneWidget);
      final btn = tester.widget<FilledButton>(
        find.byKey(const ValueKey('recipe-add-shopping')),
      );
      expect(btn.onPressed, isNull);
      expect(state.addShoppingRecipes, isEmpty);

      // 分析失败 → 错误提示 + 重试（服务端异常，不应展示「材料齐全」）
      state.analyzeError = ApiException(500, '分析服务暂时不可用');
      await _tapVisible(tester, find.byKey(const ValueKey('recipe-missing')));
      expect(state.analyzedRecipes, ['r2', 'r2']);
      expect(find.text('材料齐全，可以开做了'), findsNothing);
      expect(find.text('分析失败：分析服务暂时不可用'), findsOneWidget);
      expect(find.text('缺少食材（0）'), findsNothing);
      // 重试成功 → 恢复「缺料/齐全」展示
      state.analyzeError = null;
      state.analyzeResult = <String, dynamic>{
        'missing': [
          {'name': '小葱', 'qty': '1 根', 'have': <dynamic>[], 'reason': '无库存'},
        ],
      };
      await _tapVisible(
        tester,
        find.byKey(const ValueKey('recipe-missing-retry')),
      );
      expect(state.analyzedRecipes, ['r2', 'r2', 'r2']);
      expect(find.textContaining('分析失败'), findsNothing);
      expect(find.text('缺少食材（1）'), findsOneWidget);
      expect(find.text('小葱 1 根'), findsOneWidget);
      await _unmount(tester);
    });

    testWidgets('餐单：按日期/餐次分组，关联菜谱自动填标题，保存后可删除', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final today = dateOnly(DateTime.now());
      final tomorrow = DateTime(today.year, today.month, today.day + 1);
      final state = _FakeAppState(
        recipesInit: [
          {'id': 'r1', 'name': '番茄炒蛋', 'ingredients_json': '[]', 'steps': '炒'},
        ],
        meals: [
          {
            'id': 'm1',
            'plan_date': formatDate(today),
            'meal_type': 'dinner',
            'title': '番茄炒蛋',
            'recipe_id': 'r1',
            'notes': '少放盐',
          },
          {
            'id': 'm2',
            'plan_date': formatDate(tomorrow),
            'meal_type': 'breakfast',
            'title': '明天的早餐',
          },
        ],
      );
      addTearDown(state.dispose);
      await _pumpKitchen(tester, state);
      await tester.tap(find.text('餐单'));
      await tester.pumpAndSettle();

      // 日期条里的「今天」chip；标题是合并文本「今天 · 周X」
      expect(find.text('今天'), findsOneWidget);
      expect(find.textContaining('今天 · 周'), findsOneWidget);
      expect(
        find.byKey(ValueKey('meal-day-${formatDate(today)}')),
        findsOneWidget,
      );
      expect(
        find.byKey(ValueKey('meal-day-${formatDate(tomorrow)}')),
        findsOneWidget,
      );
      // 只显示所选日期（今天）的餐
      expect(find.byKey(const ValueKey('meal-card-m1')), findsOneWidget);
      expect(find.byKey(const ValueKey('meal-card-m2')), findsNothing);
      expect(find.text('明天的早餐'), findsNothing);
      expect(find.text('晚餐'), findsOneWidget);
      expect(find.text('午餐'), findsNothing);
      expect(find.text('少放盐'), findsOneWidget);
      // m1 关联的菜谱名（卡片标题 + 关联副标题）
      expect(find.text('番茄炒蛋'), findsNWidgets(2));
      expect(find.byIcon(Icons.menu_book_outlined), findsOneWidget);

      // 切到明天的日期条 → 显示 m2 早餐
      await tester.tap(
        find.byKey(ValueKey('meal-day-${formatDate(tomorrow)}')),
      );
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('meal-card-m2')), findsOneWidget);
      expect(find.byKey(const ValueKey('meal-card-m1')), findsNothing);
      expect(find.text('早餐'), findsOneWidget);
      expect(find.text('晚餐'), findsNothing);
      // 切回今天
      await tester.tap(find.byKey(ValueKey('meal-day-${formatDate(today)}')));
      await tester.pumpAndSettle();

      // 排午餐：关联菜谱 → 自动填标题 → 保存
      await tester.tap(find.byKey(const ValueKey('meal-add')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('meal-save')), findsOneWidget);
      expect(find.text('排一餐'), findsNWidgets(2)); // 页面按钮 + 弹层标题
      await tester.tap(find.byKey(const ValueKey('meal-type-lunch')));
      await tester.pump();
      await tester.ensureVisible(find.byKey(const ValueKey('meal-recipe')));
      await tester.tap(find.byKey(const ValueKey('meal-recipe')));
      await tester.pumpAndSettle();
      final option = find.descendant(
        of: find.byType(DropdownMenuItem<String>),
        matching: find.text('番茄炒蛋'),
      );
      await tester.tap(option.last);
      await tester.pumpAndSettle();
      final titleField = tester.widget<TextFormField>(
        find.byKey(const ValueKey('meal-title')),
      );
      expect(titleField.controller!.text, '番茄炒蛋');
      await _tapVisible(tester, find.byKey(const ValueKey('meal-save')));

      expect(state.savedMeals, hasLength(1));
      final body = state.savedMeals.single;
      expect(body.containsKey('id'), isFalse);
      expect(body['plan_date'], formatDate(today));
      expect(body['meal_type'], 'lunch');
      expect(body['title'], '番茄炒蛋');
      expect(body['recipe_id'], 'r1');
      expect(body['notes'], isNull);
      expect(find.byKey(const ValueKey('meal-card-meal-3')), findsOneWidget);
      expect(find.text('午餐'), findsOneWidget);

      // 删除 m1：先取消，再确认
      await _tapVisible(tester, find.byKey(const ValueKey('meal-delete-m1')));
      expect(find.text('删除这一餐'), findsOneWidget);
      await tester.tap(find.text('取消').last);
      await tester.pumpAndSettle();
      expect(state.deletedMeals, isEmpty);
      await _tapVisible(tester, find.byKey(const ValueKey('meal-delete-m1')));
      await tester.tap(find.byKey(const ValueKey('confirm-delete-ok')));
      await tester.pumpAndSettle();
      expect(state.deletedMeals, ['m1']);
      expect(find.byKey(const ValueKey('meal-card-m1')), findsNothing);
      expect(find.byKey(const ValueKey('meal-card-meal-3')), findsOneWidget);
      await _unmount(tester);
    });

    testWidgets('识图入库：相册选图 → 识别结果勾选确认 → 仅勾选项批量入库', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final state = _FakeAppState();
      addTearDown(state.dispose);
      final bytes = Uint8List.fromList([1, 2, 3, 4, 5]);
      ImageSource? picked;
      String? recognizedKind;
      String? recognizedMime;
      String? recognizedData;

      await _pumpKitchen(
        tester,
        state,
        picker: (source) async {
          picked = source;
          return XFile.fromData(
            bytes,
            path: 'pantry.png',
            name: 'pantry.png',
            mimeType: 'image/png',
          );
        },
        recognizer: (kind, data, mime) async {
          recognizedKind = kind;
          recognizedData = data;
          recognizedMime = mime;
          return <String, dynamic>{
            'kind': kind,
            'fields': <String, dynamic>{},
            'items': <Map<String, dynamic>>[
              {
                'name': '番茄',
                'qty': '2个',
                'category': '蔬菜',
                'expiry_date': '2026-12-25',
              },
              {'name': '土豆', 'qty': '3个', 'category': '蔬菜'},
            ],
            'warnings': <String>['第 2 行数量不清晰，请核对'],
          };
        },
      );

      await tester.tap(find.byKey(const ValueKey('pantry-recognize')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('pantry-source-camera')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('pantry-source-gallery')));
      await tester.pumpAndSettle();

      expect(picked, ImageSource.gallery);
      expect(recognizedKind, 'pantry');
      expect(recognizedMime, 'image/png');
      expect(recognizedData, base64Encode(bytes));

      expect(find.text('识别结果'), findsOneWidget);
      expect(find.text('番茄 × 2个'), findsOneWidget);
      expect(find.text('土豆 × 3个'), findsOneWidget);
      expect(find.text('第 2 行数量不清晰，请核对'), findsOneWidget);
      expect(find.text('确认入库（2）'), findsOneWidget);

      // 取消勾选「土豆」→ 只入库番茄
      await tester.tap(find.byKey(const ValueKey('recognize-item-1')));
      await tester.pump();
      expect(find.text('确认入库（1）'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('recognize-toggle-all')));
      await tester.pump();
      expect(find.text('取消全选'), findsOneWidget);
      expect(find.text('确认入库（2）'), findsOneWidget);
      // 再点到只选番茄：先取消全选，再勾番茄
      await tester.tap(find.byKey(const ValueKey('recognize-toggle-all')));
      await tester.pump();
      expect(find.text('确认入库（0）'), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('recognize-item-0')));
      await tester.pump();

      await tester.tap(find.byKey(const ValueKey('recognize-confirm')));
      await tester.pumpAndSettle();

      expect(state.pantryBatches, hasLength(1));
      final batch = state.pantryBatches.single;
      expect(batch, hasLength(1));
      expect(batch.single['name'], '番茄');
      expect(batch.single['qty'], '2个');
      expect(batch.single['category'], '蔬菜');
      expect(batch.single['expiry_date'], '2026-12-25');
      expect(batch.single['location'], isNull);
      expect(find.text('已入库 1 件'), findsOneWidget);
      expect(find.text('识别结果'), findsNothing);
      expect(
        find.byKey(const ValueKey('pantry-item-pantry-1')),
        findsOneWidget,
      );
      expect(find.text('番茄'), findsOneWidget);
      expect(find.text('土豆'), findsNothing);
      // 卡片副标题是「分类 · 位置」合并文本（无分类时只显示分类）
      expect(find.text('蔬菜'), findsOneWidget);
      expect(find.textContaining('冷藏'), findsNothing);
      await _unmount(tester);
    });

    testWidgets('识图入库：识别服务失败时提示且不弹确认层', (tester) async {
      SharedPreferences.setMockInitialValues({});
      final state = _FakeAppState();
      addTearDown(state.dispose);
      await _pumpKitchen(
        tester,
        state,
        picker: (source) async => XFile.fromData(
          Uint8List.fromList([9, 9, 9]),
          path: 'pantry.jpg',
          name: 'pantry.jpg',
          mimeType: 'image/jpeg',
        ),
        recognizer: (kind, data, mime) async {
          throw ApiException(429, '今日识别次数已用完');
        },
      );

      await tester.tap(find.byKey(const ValueKey('pantry-recognize')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('pantry-source-camera')));
      await tester.pumpAndSettle();

      expect(find.textContaining('识别次数已用完'), findsOneWidget);
      expect(find.text('识别结果'), findsNothing);
      expect(state.pantryBatches, isEmpty);
      // 失败后按钮恢复可用
      final btn = tester.widget<OutlinedButton>(
        find.byKey(const ValueKey('pantry-recognize')),
      );
      expect(btn.onPressed, isNotNull);
      await _unmount(tester);
    });
  });
}

/// 测试辅助：从 ingredients_json 里取出名称列表。
List<String> decodeIngredientNames(String raw) =>
    parseIngredientsJson(raw).map((e) => e['name']!).toList();
