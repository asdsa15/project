// v1.8 识图 2.0：小票识别结果模型（纯 Dart，无 Flutter 依赖，便于单测与复用）。
//
// 服务端 `POST /api/recognize-image`（kind=receipt，或 kind=auto 且 detected_kind=receipt）返回：
//   {
//     kind, detected_kind?,
//     receipt: {merchant, occurred_at, subtotal, discount, paid_amount,
//               items:[{name, qty, unit_price, line_total, is_food, est_shelf_days}],
//               matched_payment_event_id?, matched_shopping_ids?},
//     fields: {...}, warnings: [...], field_confidence: {merchant|occurred_at|subtotal|discount|paid_amount|items: high|medium|low}
//   }
// 为兼容 v1.8 服务端迭代，字段缺失/类型漂移时尽量回退到 fields 或合理默认值。

/// 金额四舍五入到分。
double moneyRound(num v) {
  final r = (v * 100).roundToDouble() / 100;
  return r == 0 ? 0 : r;
}

/// 宽松解析金额：支持 num、`"¥1,234.50"`、`"12元"`、空串；无法解析返回 null。
double? parseMoney(dynamic v) {
  if (v == null) return null;
  if (v is num) {
    if (v.isNaN || v.isInfinite) return null;
    return moneyRound(v);
  }
  var s = v.toString().trim();
  if (s.isEmpty) return null;
  s = s.replaceAll(RegExp(r'[¥￥$,，\s元]'), '');
  // 全角负号 / 括号负数
  s = s.replaceAll('－', '-').replaceAll('—', '-');
  final parsed = double.tryParse(s);
  if (parsed == null || parsed.isNaN || parsed.isInfinite) return null;
  return moneyRound(parsed);
}

/// 金额展示：固定两位小数；null → `—`。
String formatReceiptMoney(double? v) {
  if (v == null) return '—';
  return v.toStringAsFixed(2);
}

/// 数值输入回填文本：整数不带 `.0`，其余去掉多余的尾零。
String moneyInputText(double? v) {
  if (v == null) return '';
  final s = moneyRound(v).toStringAsFixed(2);
  return s.replaceFirst(RegExp(r'\.?0+$'), '');
}

int? _parseIntLoose(dynamic v) {
  if (v == null) return null;
  if (v is int) return v;
  if (v is num) return v.round();
  final s = v.toString().trim();
  if (s.isEmpty) return null;
  return int.tryParse(s) ?? double.tryParse(s)?.round();
}

String _qtyText(dynamic v) {
  if (v == null) return '';
  if (v is num) {
    if (v.isNaN || v.isInfinite) return '';
    return v == v.roundToDouble() ? v.round().toString() : v.toString();
  }
  return v.toString().trim();
}

Map<String, dynamic> asStringKeyedMap(dynamic v) {
  if (v is Map) {
    return v.map((k, val) => MapEntry(k.toString(), val));
  }
  return <String, dynamic>{};
}

/// 小票商品行。
class ReceiptLine {
  String name;
  String qty;
  double? unitPrice;
  double? lineTotal;
  bool isFood;
  int? estShelfDays;

  ReceiptLine({
    this.name = '',
    this.qty = '1',
    this.unitPrice,
    this.lineTotal,
    this.isFood = true,
    this.estShelfDays,
  });

  factory ReceiptLine.fromJson(Map<String, dynamic> raw) {
    final unit = parseMoney(raw['unit_price']);
    final qtyText = _qtyText(raw['qty']);
    var line = parseMoney(raw['line_total']);
    if (line == null) {
      final q = double.tryParse(qtyText.replaceAll(',', '').trim()) ?? 0;
      line = moneyRound(q * (unit ?? 0));
    }
    return ReceiptLine(
      name: (raw['name'] ?? raw['title'] ?? '').toString().trim(),
      qty: qtyText.isEmpty ? '1' : qtyText,
      unitPrice: unit,
      lineTotal: line,
      isFood: raw['is_food'] is bool ? raw['is_food'] as bool : true,
      estShelfDays: _parseIntLoose(raw['est_shelf_days']),
    );
  }

  /// 数量数值（qty 为字符串，允许小数；非法时为 0）。
  double get qtyValue {
    final cleaned = qty.trim().replaceAll(RegExp(r'[xX×*]'), '');
    return double.tryParse(cleaned) ?? 0;
  }

  /// 按数量 × 单价计算的行小计（保留两位）。
  double computedLineTotal() => moneyRound(qtyValue * (unitPrice ?? 0));

  Map<String, dynamic> toJson() => <String, dynamic>{
        'name': name.trim(),
        'qty': qty.trim(),
        'unit_price': unitPrice,
        'line_total': lineTotal,
        'is_food': isFood,
        'est_shelf_days': estShelfDays,
      };
}

/// 小票草稿（识别结果的可编辑状态）。
class ReceiptDraft {
  String merchant;
  String occurredAt;
  double subtotal;
  double discount;
  double paidAmount;
  List<ReceiptLine> items;
  final Map<String, String> confidence;
  final String? matchedPaymentEventId;
  final List<String> matchedShoppingIds;
  final String? receiptId;
  final List<String> warnings;

  ReceiptDraft({
    this.merchant = '',
    this.occurredAt = '',
    this.subtotal = 0,
    this.discount = 0,
    this.paidAmount = 0,
    List<ReceiptLine>? items,
    Map<String, String>? confidence,
    this.matchedPaymentEventId,
    List<String>? matchedShoppingIds,
    this.receiptId,
    List<String>? warnings,
  })  : items = items ?? <ReceiptLine>[],
        confidence = confidence ?? <String, String>{},
        matchedShoppingIds = matchedShoppingIds ?? <String>[],
        warnings = warnings ?? <String>[];

  /// 从 `/api/recognize-image` 响应构造草稿（kind=receipt 或 auto→receipt）。
  /// 兼容 receipt 对象缺失时退回 fields / 顶层 items 的旧式返回。
  factory ReceiptDraft.fromRecognition(Map<String, dynamic> response) {
    final receipt = asStringKeyedMap(response['receipt']);
    final fields = asStringKeyedMap(response['fields']);

    // 优先 receipt 顶层；否则 fields 内（服务端 receiptToFields 会平铺）。items 单独回退顶层。
    final primary = receipt.isNotEmpty ? receipt : fields;
    final rawItems = primary['items'] ?? fields['items'] ?? response['items'];
    final items = <ReceiptLine>[];
    if (rawItems is List) {
      for (final it in rawItems) {
        if (it is Map) {
          final line = ReceiptLine.fromJson(asStringKeyedMap(it));
          if (line.name.isNotEmpty || line.lineTotal != null || line.unitPrice != null) {
            items.add(line);
          }
        } else if (it != null && it.toString().trim().isNotEmpty) {
          // 极端容错：items 是纯字符串（如 "牛奶 x2"）时按名称保留，金额留给用户填写。
          items.add(ReceiptLine(name: it.toString().trim(), qty: '1', unitPrice: null, lineTotal: null));
        }
      }
    }

    final lineSum = moneyRound(items.fold<double>(0, (a, it) => a + (it.lineTotal ?? 0)));
    final subtotal = parseMoney(primary['subtotal'] ?? fields['subtotal']) ?? lineSum;
    final discount = parseMoney(primary['discount'] ?? fields['discount']) ?? 0;
    final paid = parseMoney(primary['paid_amount'] ?? fields['paid_amount']) ?? moneyRound(subtotal - discount);

    String strOf(String key) {
      final v = receipt[key] ?? fields[key];
      return v == null ? '' : v.toString().trim();
    }

    // field_confidence：顶层优先，其次 receipt 内、fields 内，最后顶层 confidence。
    final conf = <String, String>{};
    void mergeConf(dynamic raw) {
      if (raw is Map) {
        raw.forEach((k, v) {
          if (v == null) return;
          final level = v.toString().trim().toLowerCase();
          if (level == 'high' || level == 'medium' || level == 'low') {
            conf[k.toString()] = level;
          }
        });
      }
    }

    mergeConf(response['confidence']);
    mergeConf(fields['field_confidence']);
    mergeConf(receipt['field_confidence']);
    mergeConf(response['field_confidence']);

    String? optStr(dynamic v) {
      if (v == null) return null;
      final s = v.toString().trim();
      return s.isEmpty ? null : s;
    }

    final shoppingIds = <String>[];
    final rawShopping = receipt['matched_shopping_ids'] ?? fields['matched_shopping_ids'];
    if (rawShopping is List) {
      for (final id in rawShopping) {
        final s = id?.toString().trim() ?? '';
        if (s.isNotEmpty && !shoppingIds.contains(s)) shoppingIds.add(s);
      }
    }

    final warningList = <String>[];
    for (final src in [response['warnings'], receipt['warnings']]) {
      if (src is List) {
        for (final w in src) {
          final s = w?.toString().trim() ?? '';
          if (s.isNotEmpty && !warningList.contains(s)) warningList.add(s);
        }
      }
    }

    final matchedPayment =
        optStr(receipt['matched_payment_event_id']) ?? optStr(fields['matched_payment_event_id']) ?? optStr(response['matched_payment_event_id']);
    final rid = optStr(receipt['receipt_id']) ?? optStr(receipt['id']) ?? optStr(response['receipt_id']) ?? optStr(response['scan_id']);

    return ReceiptDraft(
      merchant: (primary['merchant'] ?? '').toString().trim() == '' ? strOf('merchant') : (primary['merchant'] ?? '').toString().trim(),
      occurredAt: (primary['occurred_at'] ?? fields['occurred_at'] ?? '').toString().trim(),
      subtotal: subtotal,
      discount: discount,
      paidAmount: paid,
      items: items,
      confidence: conf,
      matchedPaymentEventId: matchedPayment,
      matchedShoppingIds: shoppingIds,
      receiptId: rid,
      warnings: warningList,
    );
  }

  /// 商品行合计（读取每行已解析的 line_total；编辑时由页面实时回填）。
  double lineTotalSum() => moneyRound(items.fold<double>(0, (a, it) => a + (it.lineTotal ?? 0)));

  /// 小计 − 优惠 的应付金额。
  double expectedPaid() => moneyRound(subtotal - discount);

  /// 是否任一字段为低置信。
  bool get hasLowConfidence => confidence.values.any((v) => v == 'low');

  /// 某字段置信度（high/medium/low/null）。
  String? confidenceOf(String field) => confidence[field];

  /// 提交给 `POST /api/receipts/commit` 的 payload。
  ///
  /// - `receipt_id`：幂等键（服务端未返回时由客户端生成，同一张小票重试保持不变）；
  /// - `matched_payment_event_id`：仅当用户勾选「关联到已有支付事件」时携带，
  ///   服务端据此只关联凭证、不重复创建交易；省略时服务端按新流水处理；
  /// - `matched_shopping_ids`：仅携带用户勾选的购物清单项。
  Map<String, dynamic> toCommitPayload({
    required String receiptId,
    required Set<String> selectedShoppingIds,
    required bool linkMatchedPayment,
  }) {
    final payload = <String, dynamic>{
      'receipt_id': receiptId,
      'merchant': merchant.trim(),
      'occurred_at': occurredAt.trim(),
      'subtotal': subtotal,
      'discount': discount,
      'paid_amount': paidAmount,
      'items': items.map((e) => e.toJson()).toList(growable: false),
    };
    if (linkMatchedPayment && matchedPaymentEventId != null && matchedPaymentEventId!.isNotEmpty) {
      payload['matched_payment_event_id'] = matchedPaymentEventId;
    }
    final selected = <String>[
      for (final id in matchedShoppingIds)
        if (selectedShoppingIds.contains(id)) id,
    ];
    payload['matched_shopping_ids'] = selected;
    return payload;
  }
}

/// 识别类型 → 中文展示名。
const Map<String, String> kScanKindLabels = <String, String>{
  'receipt': '小票',
  'package': '快递包裹',
  'exam': '课表',
  'timetable': '课表',
  'grade': '成绩单',
  'event': '家庭事件',
  'certificate': '证件/票据',
  'medication': '用药记录',
  'pantry': '食材/冰箱',
  'shopping': '购物清单',
  'wishlist': '心愿单',
  'unknown': '未识别',
};

String scanKindLabel(String? kind) {
  final k = (kind ?? '').trim();
  if (k.isEmpty) return '未知类型';
  return kScanKindLabels[k] ?? k;
}

/// 置信度字段名 → 中文。
const Map<String, String> kReceiptConfidenceLabels = <String, String>{
  'merchant': '商户',
  'occurred_at': '消费时间',
  'subtotal': '小计',
  'discount': '优惠',
  'paid_amount': '实付金额',
  'items': '商品明细',
};

/// 字段 key → 中文标签（auto/其它识别类型的通用字段展示）。
const Map<String, String> kScanFieldLabels = <String, String>{
  'carrier': '快递公司',
  'tracking_no': '运单号',
  'tracking_number': '运单号',
  'status': '状态',
  'recipient': '收件人',
  'phone': '电话',
  'item': '物品',
  'items': '明细',
  'estimated_delivery': '预计送达',
  'pickup_code': '取件码',
  'shelf': '取件货架',
  'school': '学校',
  'semester': '学期',
  'term': '学期',
  'week': '当前周',
  'courses': '课程',
  'course': '课程',
  'day': '星期',
  'time': '时间',
  'location': '地点',
  'teacher': '老师',
  'title': '标题',
  'name': '名称',
  'date': '日期',
  'start_date': '开始日期',
  'end_date': '结束日期',
  'time_range': '时间范围',
  'credits': '学分',
  'score': '分数',
  'gpa': '绩点',
  'exam_date': '考试时间',
  'exam_time': '考试时间',
  'seat': '座位',
  'room': '教室',
  'id': '编号',
  'number': '编号',
  'amount': '金额',
  'duration': '时长',
  'dosage': '剂量',
  'frequency': '频次',
  'medicine': '药品',
  'note': '备注',
  'notes': '备注',
  'address': '地址',
  'organizer': '组织者',
  'participant': '参与者',
  'participants': '参与者',
  'type': '类型',
  'issuer': '签发机构',
  'expires_at': '有效期至',
  'expiry_date': '有效期至',
  'category': '分类',
  'priority': '优先级',
  'quantity': '数量',
  'price': '价格',
  'brand': '品牌',
  'model': '型号',
  'shelf_days': '可存放天数',
  'start_time': '开始时间',
  'end_time': '结束时间',
  'weekday': '星期',
  'classroom': '教室',
  'total': '合计',
  'count': '数量',
};

String scanFieldLabel(String key) => kScanFieldLabels[key] ?? key;
