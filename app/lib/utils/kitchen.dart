/// 家庭厨房（1.4.9）的纯数据解析、格式化与校验（不依赖 Flutter，便于单测）。
library;

import 'dart:convert';

import 'kitchen_insights.dart' show normalizeMinQty;

/// 库存分类建议（服务端为自由文本，这里只做 chips 建议）。
const List<String> kPantryCategories = [
  '蔬菜',
  '肉蛋',
  '乳品',
  '主食',
  '调料',
  '水果',
  '冷冻',
  '其他',
];

/// 存放位置建议。
const List<String> kPantryLocations = ['冷藏', '冷冻', '常温', '橱柜'];

/// 菜谱分类建议。
const List<String> kRecipeCategories = ['家常菜', '汤羹', '主食', '早餐', '凉菜', '甜品'];

/// 餐次 key（与服务端 CHECK 约束一致，按一天中的顺序排列）。
const List<String> kMealTypes = ['breakfast', 'lunch', 'dinner'];

/// 把 [DateTime] 归一为当天零点（本地时区）。
DateTime dateOnly(DateTime d) => DateTime(d.year, d.month, d.day);

/// 格式化为 `YYYY-MM-DD`。
String formatDate(DateTime d) =>
    '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// 解析 `YYYY-MM-DD`（容忍尾部时间部分），非法/空返回 null。
DateTime? parseDateText(String? raw) {
  final s = (raw ?? '').trim();
  if (s.isEmpty) return null;
  final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})').firstMatch(s);
  if (m == null) return null;
  final y = int.parse(m.group(1)!);
  final mo = int.parse(m.group(2)!);
  final da = int.parse(m.group(3)!);
  final d = DateTime(y, mo, da);
  if (d.year != y || d.month != mo || d.day != da) return null;
  return d;
}

/// `MM-DD` 短日期（用于日期选择条）。
String monthDayLabel(DateTime d) =>
    '${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

/// 周几中文：周一…周日。
String weekdayLabel(DateTime d) {
  const names = ['一', '二', '三', '四', '五', '六', '日'];
  return '周${names[(d.weekday - 1) % 7]}';
}

/// 相对今天的口语称呼：今天 / 明天 / 周X。
String dayShortLabel(DateTime d, DateTime now) {
  final today = dateOnly(now);
  final target = dateOnly(d);
  final diff = target.difference(today).inDays;
  if (diff == 0) return '今天';
  if (diff == 1) return '明天';
  if (diff == -1) return '昨天';
  return weekdayLabel(target);
}

/// 从今天（含）起连续 [n] 天的日期列表（均为当天零点，可跨月/跨年）。
List<DateTime> nextDays(DateTime now, [int n = 7]) {
  final today = dateOnly(now);
  final count = n < 0 ? 0 : n;
  return [
    for (var i = 0; i < count; i++)
      DateTime(today.year, today.month, today.day + i),
  ];
}

/// 餐次中文名；未知/缺省回退「其他」。
String mealTypeLabel(String? mealType) {
  switch ((mealType ?? '').trim()) {
    case 'breakfast':
      return '早餐';
    case 'lunch':
      return '午餐';
    case 'dinner':
      return '晚餐';
    default:
      return '其他';
  }
}

/// 餐次排序权重（早餐 0 / 午餐 1 / 晚餐 2 / 其他 3）。
int mealTypeOrder(String? mealType) {
  switch ((mealType ?? '').trim()) {
    case 'breakfast':
      return 0;
    case 'lunch':
      return 1;
    case 'dinner':
      return 2;
    default:
      return 3;
  }
}

/// 解析菜谱的 `ingredients_json`：容忍 JSON 字符串 / 已解码的 List / 非法值，
/// 元素可为字符串或 `{name, qty}`，统一为 `{name, qty}` 并丢弃空名称。
List<Map<String, String>> parseIngredientsJson(dynamic raw) {
  dynamic data = raw;
  if (data is String) {
    final t = data.trim();
    if (t.isEmpty) return const [];
    try {
      data = jsonDecode(t);
    } catch (_) {
      return const [];
    }
  }
  if (data is! List) return const [];
  final out = <Map<String, String>>[];
  for (final e in data) {
    var name = '';
    var qty = '';
    if (e is String) {
      name = e.trim();
    } else if (e is Map) {
      final rawName = e['name'];
      final rawQty = e['qty'];
      name = rawName == null ? '' : rawName.toString().trim();
      qty = rawQty == null ? '' : rawQty.toString().trim();
    }
    if (name.isEmpty) continue;
    out.add({'name': name, 'qty': qty});
  }
  return out;
}

/// 编码食材列表为 `ingredients_json`（始终是 `List<Map<String,String>>` 的 JSON）。
/// 空名称行被丢弃，name/qty 去掉首尾空白。
String encodeIngredients(List<Map<String, String>> ingredients) {
  final list = <Map<String, String>>[];
  for (final e in ingredients) {
    final name = (e['name'] ?? '').trim();
    if (name.isEmpty) continue;
    list.add({'name': name, 'qty': (e['qty'] ?? '').trim()});
  }
  return jsonEncode(list);
}

/// 单行食材展示：`番茄 2个`，没有数量时只显示名称。
String formatIngredient(Map<String, String> ingredient) {
  final name = (ingredient['name'] ?? '').trim();
  final qty = (ingredient['qty'] ?? '').trim();
  return qty.isEmpty ? name : '$name $qty';
}

/// 到期状态：`expired`（已过期）/ `soon`（今天起 3 天内到期）/ `ok`（更晚）/ `none`（未填或非法）。
/// 以自然日计算，[now] 可注入便于测试。
String pantryStatus(String? expiryDate, {DateTime? now}) {
  final days = pantryDaysLeft(expiryDate, now: now);
  if (days == null) return 'none';
  if (days < 0) return 'expired';
  if (days <= 3) return 'soon';
  return 'ok';
}

/// 距离到期还有多少天：负数表示已过期天数，0 表示今天到期；未填/非法返回 null。
int? pantryDaysLeft(String? expiryDate, {DateTime? now}) {
  final exp = parseDateText(expiryDate);
  if (exp == null) return null;
  final t = now ?? DateTime.now();
  final today = DateTime.utc(t.year, t.month, t.day);
  final target = DateTime.utc(exp.year, exp.month, exp.day);
  return target.difference(today).inDays;
}

/// 到期徽标文案：`已过期 N 天` / `今天到期` / `N 天后到期` / `未填到期`。
String pantryStatusLabel(String? expiryDate, {DateTime? now}) {
  final days = pantryDaysLeft(expiryDate, now: now);
  if (days == null) return '未填到期';
  if (days < 0) return '已过期 ${-days} 天';
  if (days == 0) return '今天到期';
  return '$days 天后到期';
}

/// 缺料分析里 `via` 的可读说明。
String missingViaLabel(String? via) {
  switch ((via ?? '').trim()) {
    case 'exact':
      return '同名匹配';
    case 'alias':
      return '别名匹配';
    case 'contains':
      return '名称包含';
    case 'ai':
      return 'AI 同义匹配';
    default:
      return '';
  }
}

String? _clean(String? v) {
  final t = (v ?? '').trim();
  return t.isEmpty ? null : t;
}

/// 组装库存条目请求体（新条目不带 id，由 AppState 生成 uuid）。
Map<String, dynamic> buildPantryItemBody({
  String? id,
  required String name,
  String? qty,
  String? category,
  String? expiryDate,
  String? location,
  String? note,
  dynamic minQty,
}) {
  final cleanId = _clean(id);
  return {
    'id': ?cleanId,
    'name': name.trim(),
    'qty': _clean(qty),
    'category': _clean(category),
    'expiry_date': _clean(expiryDate),
    'location': _clean(location),
    'note': _clean(note),
    if (minQty != null) 'min_qty': normalizeMinQty(minQty),
  };
}

/// 组装菜谱请求体：`ingredients_json` 为紧凑 JSON 字符串，`is_favorite` 为 1/0。
Map<String, dynamic> buildRecipeBody({
  String? id,
  required String name,
  String? category,
  List<Map<String, String>> ingredients = const [],
  String? steps,
  String? notes,
  bool isFavorite = false,
}) {
  final cleanId = _clean(id);
  return {
    'id': ?cleanId,
    'name': name.trim(),
    'category': _clean(category),
    'ingredients_json': encodeIngredients(ingredients),
    'steps': _clean(steps),
    'notes': _clean(notes),
    'is_favorite': isFavorite ? 1 : 0,
  };
}

/// 组装餐单请求体：日期规范为 `YYYY-MM-DD`，餐次非法时回退 `dinner`。
Map<String, dynamic> buildMealPlanBody({
  String? id,
  required DateTime planDate,
  required String mealType,
  required String title,
  String? recipeId,
  String? notes,
}) {
  final cleanId = _clean(id);
  return {
    'id': ?cleanId,
    'plan_date': formatDate(planDate),
    'meal_type': kMealTypes.contains(mealType) ? mealType : 'dinner',
    'title': title.trim(),
    'recipe_id': _clean(recipeId),
    'notes': _clean(notes),
  };
}

/// 菜谱缺料分析（`GET /api/kitchen/recipes/:id/missing`）的整理结果。
class KitchenMissingInfo {
  /// 库存里已有的食材（服务端 `ingredients` 中 `in_pantry == true` 的项）。
  final List<Map<String, dynamic>> have;

  /// 缺少的食材。
  final List<Map<String, dynamic>> missing;

  /// 服务端提示（如 AI 归一不可用已回退本地规则）。
  final List<String> warnings;

  /// 本次是否使用了 AI 归一。
  final bool aiUsed;

  const KitchenMissingInfo({
    this.have = const [],
    this.missing = const [],
    this.warnings = const [],
    this.aiUsed = false,
  });

  bool get complete => missing.isEmpty;
}

/// 容错解析缺料分析响应：`missing` 缺失时由 `ingredients` 中未命中项兜底推导。
KitchenMissingInfo parseMissingResult(Map<String, dynamic> res) {
  final ingredients = kitchenMapList(res['ingredients']);
  final have = <Map<String, dynamic>>[
    for (final e in ingredients)
      if (e['in_pantry'] == true) e,
  ];
  final missing = <Map<String, dynamic>>[];
  if (res['missing'] is List) {
    missing.addAll(kitchenMapList(res['missing']));
  } else {
    for (final e in ingredients) {
      if (e['in_pantry'] != true) missing.add(e);
    }
  }
  final warnings = <String>[];
  final rawWarnings = res['warnings'];
  if (rawWarnings is List) {
    for (final w in rawWarnings) {
      if (w is String && w.trim().isNotEmpty) warnings.add(w.trim());
    }
  }
  return KitchenMissingInfo(
    have: have,
    missing: missing,
    warnings: warnings,
    aiUsed: res['ai_used'] == true,
  );
}

/// 把动态列表（`[{...}]`）安全转换成 `List<Map<String, dynamic>>`。
List<Map<String, dynamic>> kitchenMapList(dynamic raw) {
  if (raw is! List) return const [];
  return [
    for (final e in raw)
      if (e is Map) Map<String, dynamic>.from(e),
  ];
}
