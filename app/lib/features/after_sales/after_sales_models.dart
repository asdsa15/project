// LifeOS 2.7.x · 售后管理（退货退款 / 换货 / 换新 / 保修）的数据模型与纯函数。
//
// 约定：
//   - 服务端金额一律是整数「分」；客户端只在输入/展示时与「元」互转，
//     解析走字符串 → 整数，绝不经过 double，避免 0.1 + 0.2 之类的舍入漂移。
//   - 期限是 `YYYY-MM-DD` 或 null；未知就保持 null，客户端不推算、不编造。
//   - 状态/文案映射只是展示层；是否允许退款、是否结清以服务端返回为准。

import 'dart:math' as math;

import '../../services/app_state.dart';

/// 与 server/src/lib/after-sales.ts 的 MAX_AFTER_SALES_CENTS 对齐（10 亿元）。
const int kMaxAfterSalesCents = 100000000000;

/* -------------------------------------------------------------------------- */
/*                               金额：分 ↔ 元                                */
/* -------------------------------------------------------------------------- */

class MoneyParseResult {
  final int? cents;
  final String? error;

  const MoneyParseResult.ok(this.cents) : error = null;
  const MoneyParseResult.error(this.error) : cents = null;

  bool get ok => cents != null;
}

/// 把用户输入的「元」字符串解析为整数「分」。
///
/// 纯整数运算：整数部分 * 100 + 小数部分（补齐两位）。
/// 规则：必填；只允许阿拉伯数字与最多一个小数点；最多两位小数；
/// 结果必须 > 0（除非 [allowZero]）且不超过 [kMaxAfterSalesCents]。
MoneyParseResult parseAfterSalesMoney(String raw, {bool allowZero = false}) {
  final s = raw.replaceAll(RegExp(r'[,，\s]'), '');
  if (s.isEmpty) return const MoneyParseResult.error('请输入金额');
  if (s.startsWith('-')) return const MoneyParseResult.error('金额必须大于 0');
  final m = RegExp(r'^(\d{1,10})(?:\.(\d+))?$').firstMatch(s);
  if (m == null) {
    return const MoneyParseResult.error('请输入正确的金额（例如 199.90）');
  }
  final fracRaw = m.group(2) ?? '';
  if (fracRaw.length > 2) {
    return const MoneyParseResult.error('金额最多保留两位小数');
  }
  final whole = int.tryParse(m.group(1)!);
  if (whole == null) return const MoneyParseResult.error('请输入正确的金额（例如 199.90）');
  final frac = fracRaw.padRight(2, '0');
  final cents = whole * 100 + int.parse(frac);
  if (cents > kMaxAfterSalesCents) {
    return const MoneyParseResult.error('金额超出上限');
  }
  if (cents == 0 && !allowZero) {
    return const MoneyParseResult.error('金额必须大于 0');
  }
  return MoneyParseResult.ok(cents);
}

/// 整数「分」→ 输入框里的「元」文本（无货币符号、无千分位、固定两位小数）。
String yuanInputFromCents(int cents) {
  final neg = cents < 0;
  final abs = cents.abs();
  final frac = (abs % 100).toString().padLeft(2, '0');
  return '${neg ? '-' : ''}${abs ~/ 100}.$frac';
}

/// 整数「分」→ 展示文案，例如 1234550 → `¥12,345.50`。
String formatCents(int cents) {
  final neg = cents < 0;
  final abs = cents.abs();
  final whole = (abs ~/ 100).toString();
  final frac = (abs % 100).toString().padLeft(2, '0');
  final buf = StringBuffer();
  for (var i = 0; i < whole.length; i++) {
    if (i > 0 && (whole.length - i) % 3 == 0) buf.write(',');
    buf.write(whole[i]);
  }
  return '${neg ? '-' : ''}¥$buf.$frac';
}

/// 账本里的 amount 是「元」的 num（历史字段，仅用于展示来源流水），
/// 显示时四舍五入到分；不参与退款金额计算。
int? centsFromYuanValue(dynamic value) {
  if (value is num) {
    if (!value.isFinite) return null;
    return (value * 100).round();
  }
  final s = value?.toString().trim() ?? '';
  if (s.isEmpty) return null;
  final parsed = parseAfterSalesMoney(s, allowZero: true);
  return parsed.cents;
}

/* -------------------------------------------------------------------------- */
/*                                   日期                                     */
/* -------------------------------------------------------------------------- */

String _two(int n) => n.toString().padLeft(2, '0');

/// DateTime → `YYYY-MM-DD`（本地日历日）。
String formatYmd(DateTime d) => '${d.year.toString().padLeft(4, '0')}-${_two(d.month)}-${_two(d.day)}';

/// 严格解析 `YYYY-MM-DD`（拒绝 2026-02-30 这类不存在的日期）；失败返回 null。
DateTime? parseYmd(String? raw) {
  final s = (raw ?? '').trim();
  final m = RegExp(r'^(\d{4})-(\d{2})-(\d{2})$').firstMatch(s);
  if (m == null) return null;
  final y = int.parse(m.group(1)!);
  final mo = int.parse(m.group(2)!);
  final d = int.parse(m.group(3)!);
  if (y < 1 || mo < 1 || mo > 12 || d < 1 || d > 31) return null;
  final dt = DateTime(y, mo, d);
  if (dt.year != y || dt.month != mo || dt.day != d) return null;
  return dt;
}

String? ymdOrNull(DateTime? d) => d == null ? null : formatYmd(d);

String? _text(dynamic v) {
  final s = v?.toString().trim() ?? '';
  if (s.isEmpty || s == 'null') return null;
  return s;
}

int _intOf(dynamic v, [int fallback = 0]) {
  if (v is int) return v;
  if (v is num) return v.round();
  return int.tryParse(v?.toString() ?? '') ?? fallback;
}

int? _nullableIntOf(dynamic v) {
  if (v == null) return null;
  if (v is int) return v;
  if (v is num) return v.round();
  return int.tryParse(v.toString());
}

bool _boolOf(dynamic v) => v == true || v == 1 || v?.toString().toLowerCase() == 'true';

Map<String, dynamic> _mapOf(dynamic v) {
  if (v is Map) return Map<String, dynamic>.from(v);
  return const <String, dynamic>{};
}

List<Map<String, dynamic>> _listOfMaps(dynamic v) {
  if (v is! List) return const <Map<String, dynamic>>[];
  final out = <Map<String, dynamic>>[];
  for (final e in v) {
    if (e is Map) out.add(Map<String, dynamic>.from(e));
  }
  return out;
}

/// ISO 时间 → 本地 `YYYY-MM-DD HH:mm`；解析失败返回原串（为空返回空串）。
String formatLocalDateTime(String? raw) {
  final s = (raw ?? '').trim();
  if (s.isEmpty) return '';
  final d = DateTime.tryParse(s);
  if (d == null) return s;
  final l = d.toLocal();
  return '${formatYmd(l)} ${_two(l.hour)}:${_two(l.minute)}';
}

/// ISO 时间 → 本地 `YYYY-MM-DD`（用于来源流水列表）。
String formatLocalDate(String? raw) {
  final s = (raw ?? '').trim();
  if (s.isEmpty) return '';
  final d = DateTime.tryParse(s);
  if (d == null) return s;
  return formatYmd(d.toLocal());
}

/// 短 ID：只展示前 8 位，避免在卡片里堆长 UUID。
String shortAfterSalesId(String? id) {
  final s = (id ?? '').trim();
  if (s.isEmpty) return '';
  return s.length <= 10 ? s : '${s.substring(0, 8)}…';
}

/* -------------------------------------------------------------------------- */
/*                                  中文文案                                   */
/* -------------------------------------------------------------------------- */

const List<String> kAfterSalesResolutions = <String>['return', 'exchange', 'asset', 'warranty'];

String resolutionLabel(String resolution) {
  switch (resolution) {
    case 'return':
      return '退货退款';
    case 'exchange':
      return '换货';
    case 'asset':
      return '换新';
    case 'warranty':
      return '保修';
  }
  return resolution;
}

String caseStatusLabel(String status) {
  switch (status) {
    case 'open':
      return '处理中';
    case 'partially_settled':
      return '部分结清';
    case 'settled':
      return '已结清';
  }
  return status;
}

String itemStatusLabel(String status) {
  switch (status) {
    case 'opened':
      return '待处理';
    case 'return_shipped':
      return '已寄回';
    case 'awaiting_refund':
      return '等待退款';
    case 'partially_refunded':
      return '部分退款';
    case 'settled':
      return '已结清';
    case 'replacement_shipped':
      return '换货已寄出';
    case 'replacement_received':
      return '换货已收到';
    case 'warranty_active':
      return '保修中';
  }
  return status;
}

String eventTypeLabel(String type) {
  switch (type) {
    case 'case_created':
      return '创建售后单';
    case 'item_opened':
      return '登记售后条目';
    case 'return_shipped':
      return '已寄回商品';
    case 'awaiting_refund':
      return '等待商家退款';
    case 'partially_refunded':
      return '收到部分退款';
    case 'settled':
      return '已结清';
    case 'replacement_shipped':
      return '换货已寄出';
    case 'replacement_received':
      return '已收到换货';
    case 'warranty_active':
      return '保修生效';
    case 'note_added':
      return '添加备注';
    case 'note':
      return '备注';
    case 'deadline_updated':
      return '更新期限';
    case 'warranty_updated':
      return '更新保修期';
    case 'shipment_updated':
      return '更新物流信息';
    case 'asset_linked':
      return '关联资产';
    case 'case_updated':
      return '更新售后单';
  }
  return type;
}

/* -------------------------------------------------------------------------- */
/*                                   模型                                     */
/* -------------------------------------------------------------------------- */

class AfterSalesShipment {
  final String? carrier;
  final String? trackingNo;
  final String? trackingUrl;
  final String? note;

  const AfterSalesShipment({this.carrier, this.trackingNo, this.trackingUrl, this.note});

  bool get isEmpty =>
      (carrier ?? '').trim().isEmpty &&
      (trackingNo ?? '').trim().isEmpty &&
      (trackingUrl ?? '').trim().isEmpty &&
      (note ?? '').trim().isEmpty;

  /// 只显示用户真正填写过的内容，不生成假单号、不显示占位物流。
  String get displayText {
    final parts = <String>[];
    if ((carrier ?? '').trim().isNotEmpty) parts.add(carrier!.trim());
    if ((trackingNo ?? '').trim().isNotEmpty) parts.add('运单号 ${trackingNo!.trim()}');
    if (parts.isEmpty && (trackingUrl ?? '').trim().isNotEmpty) parts.add('已填写物流链接');
    return parts.join(' · ');
  }

  factory AfterSalesShipment.fromJson(Map<String, dynamic> json) => AfterSalesShipment(
        carrier: _text(json['carrier']),
        trackingNo: _text(json['tracking_no']),
        trackingUrl: _text(json['tracking_url']),
        note: _text(json['note']),
      );
}

class AfterSalesItem {
  final String id;
  final String caseId;
  final int lineNo;
  final String name;
  final num quantity;
  final int? paidCents;
  final int refundableCents;
  final int refundedCents;
  final int remainingCents;
  final String resolution;
  final String status;
  final String? deadline;
  final String? deadlineState;
  final int? daysUntilDeadline;
  final String? warrantyExpiry;
  final String? warrantyExpiryEffective;
  final int? warrantyRemainingDays;
  final bool warrantyActive;
  final String? assetId;
  final String? assetDocumentId;
  final AfterSalesShipment? shipment;
  final String? note;
  final String? settledAt;
  final int version;
  final String createdAt;
  final String updatedAt;

  const AfterSalesItem({
    required this.id,
    required this.caseId,
    required this.lineNo,
    required this.name,
    required this.quantity,
    required this.paidCents,
    required this.refundableCents,
    required this.refundedCents,
    required this.remainingCents,
    required this.resolution,
    required this.status,
    required this.deadline,
    required this.deadlineState,
    required this.daysUntilDeadline,
    required this.warrantyExpiry,
    required this.warrantyExpiryEffective,
    required this.warrantyRemainingDays,
    required this.warrantyActive,
    required this.assetId,
    required this.assetDocumentId,
    required this.shipment,
    required this.note,
    required this.settledAt,
    required this.version,
    required this.createdAt,
    required this.updatedAt,
  });

  factory AfterSalesItem.fromJson(Map<String, dynamic> json) {
    final rawShipment = json['shipment'];
    AfterSalesShipment? shipment;
    if (rawShipment is Map) {
      final s = AfterSalesShipment.fromJson(Map<String, dynamic>.from(rawShipment));
      if (!s.isEmpty) shipment = s;
    }
    final refundable = _intOf(json['refundable_cents']);
    final refunded = _intOf(json['refunded_cents']);
    final rawRemaining = _nullableIntOf(json['remaining_cents']);
    return AfterSalesItem(
      id: _text(json['id']) ?? '',
      caseId: _text(json['case_id']) ?? '',
      lineNo: _intOf(json['line_no']),
      name: _text(json['name']) ?? '未命名条目',
      quantity: json['quantity'] is num ? json['quantity'] as num : 1,
      paidCents: _nullableIntOf(json['paid_cents']),
      refundableCents: refundable,
      refundedCents: refunded,
      remainingCents: rawRemaining ?? math.max(0, refundable - refunded),
      resolution: _text(json['resolution']) ?? 'return',
      status: _text(json['status']) ?? 'opened',
      deadline: _text(json['deadline']),
      deadlineState: _text(json['deadline_state']),
      daysUntilDeadline: _nullableIntOf(json['days_until_deadline']),
      warrantyExpiry: _text(json['warranty_expiry']),
      warrantyExpiryEffective: _text(json['warranty_expiry_effective']),
      warrantyRemainingDays: _nullableIntOf(json['warranty_remaining_days']),
      warrantyActive: _boolOf(json['warranty_active']),
      assetId: _text(json['asset_id']),
      assetDocumentId: _text(json['asset_document_id']),
      shipment: shipment,
      note: _text(json['note']),
      settledAt: _text(json['settled_at']),
      version: _intOf(json['version']),
      createdAt: _text(json['created_at']) ?? '',
      updatedAt: _text(json['updated_at']) ?? '',
    );
  }

  bool get isReturn => resolution == 'return';
  bool get isExchange => resolution == 'exchange';
  bool get isTerminal => status == 'settled' || status == 'replacement_received';

  /// 只有「退货退款」条目、且仍有待退余额时才展示/允许登记退款到账。
  /// 换货 / 换新 / 保修永远不会出现退款入口。
  bool get canRecordRefund => isReturn && status != 'settled' && remainingCents > 0;

  /// 保修状态文案：期限未知时明确写「未知」，不生成日期。
  String get warrantyText {
    final expiry = warrantyExpiryEffective ?? warrantyExpiry;
    if (expiry == null || expiry.trim().isEmpty) return '保修期未知（未填写）';
    final days = warrantyRemainingDays;
    if (days == null) {
      return warrantyActive ? '保修至 $expiry · 保修中' : '保修至 $expiry';
    }
    if (days < 0) return '保修至 $expiry · 已过保修期';
    if (days == 0) return '保修至 $expiry · 今天到期';
    return '保修至 $expiry · 剩余 $days 天';
  }

  /// 保修状态标签：期限未知时显示「保修期未知」，不显示「保修中」。
  String get warrantyBadge {
    final expiry = warrantyExpiryEffective ?? warrantyExpiry;
    if (expiry == null || expiry.trim().isEmpty) return '保修期未知';
    return warrantyActive ? '保修中' : '保修已到期';
  }
}

class AfterSalesRefund {
  final String id;
  final String caseId;
  final String itemId;
  final int amountCents;
  final String? txnId;
  final String occurredAt;
  final String? note;
  final String idempotencyKey;
  final String createdAt;

  const AfterSalesRefund({
    required this.id,
    required this.caseId,
    required this.itemId,
    required this.amountCents,
    required this.txnId,
    required this.occurredAt,
    required this.note,
    required this.idempotencyKey,
    required this.createdAt,
  });

  factory AfterSalesRefund.fromJson(Map<String, dynamic> json) => AfterSalesRefund(
        id: _text(json['id']) ?? '',
        caseId: _text(json['case_id']) ?? '',
        itemId: _text(json['item_id']) ?? '',
        amountCents: _intOf(json['amount_cents']),
        txnId: _text(json['txn_id']),
        occurredAt: _text(json['occurred_at']) ?? '',
        note: _text(json['note']),
        idempotencyKey: _text(json['idempotency_key']) ?? '',
        createdAt: _text(json['created_at']) ?? '',
      );
}

class AfterSalesEvent {
  final String id;
  final String caseId;
  final String? itemId;
  final String type;
  final String? fromStatus;
  final String? toStatus;
  final String? note;
  final Map<String, dynamic> meta;
  final String occurredAt;
  final String createdAt;

  const AfterSalesEvent({
    required this.id,
    required this.caseId,
    required this.itemId,
    required this.type,
    required this.fromStatus,
    required this.toStatus,
    required this.note,
    required this.meta,
    required this.occurredAt,
    required this.createdAt,
  });

  factory AfterSalesEvent.fromJson(Map<String, dynamic> json) => AfterSalesEvent(
        id: _text(json['id']) ?? '',
        caseId: _text(json['case_id']) ?? '',
        itemId: _text(json['item_id']),
        type: _text(json['type']) ?? '',
        fromStatus: _text(json['from_status']),
        toStatus: _text(json['to_status']),
        note: _text(json['note']),
        meta: _mapOf(json['meta']),
        occurredAt: _text(json['occurred_at']) ?? '',
        createdAt: _text(json['created_at']) ?? '',
      );

  String get label => eventTypeLabel(type);
}

class AfterSalesLink {
  final String id;
  final String itemId;
  final String? refundId;
  final String relationType;
  final String? txnId;
  final String? receiptId;
  final int amountCents;

  const AfterSalesLink({
    required this.id,
    required this.itemId,
    required this.refundId,
    required this.relationType,
    required this.txnId,
    required this.receiptId,
    required this.amountCents,
  });

  factory AfterSalesLink.fromJson(Map<String, dynamic> json) => AfterSalesLink(
        id: _text(json['id']) ?? '',
        itemId: _text(json['item_id']) ?? '',
        refundId: _text(json['refund_id']),
        relationType: _text(json['relation_type']) ?? '',
        txnId: _text(json['txn_id']),
        receiptId: _text(json['receipt_id']),
        amountCents: _intOf(json['amount_cents']),
      );
}

class AfterSalesTotals {
  final int itemCount;
  final int settledItemCount;
  final int refundableCents;
  final int refundedCents;
  final int remainingCents;

  const AfterSalesTotals({
    required this.itemCount,
    required this.settledItemCount,
    required this.refundableCents,
    required this.refundedCents,
    required this.remainingCents,
  });

  factory AfterSalesTotals.fromJson(Map<String, dynamic> json) => AfterSalesTotals(
        itemCount: _intOf(json['item_count']),
        settledItemCount: _intOf(json['settled_item_count']),
        refundableCents: _intOf(json['refundable_cents']),
        refundedCents: _intOf(json['refunded_cents']),
        remainingCents: _intOf(json['remaining_cents']),
      );
}

class AfterSalesCase {
  final String id;
  final String ownerId;
  final String title;
  final String? note;
  final String status;
  final String? deadline;
  final String? sourceTxnId;
  final String? receiptId;
  final int version;
  final String createdAt;
  final String updatedAt;
  final List<AfterSalesItem> items;
  final List<AfterSalesRefund> refunds;
  final List<AfterSalesEvent> events;
  final List<AfterSalesLink> links;
  final List<AfterSalesImpactReceipt> impactReceipts;
  final AfterSalesTotals totals;

  const AfterSalesCase({
    required this.id,
    required this.ownerId,
    required this.title,
    required this.note,
    required this.status,
    required this.deadline,
    required this.sourceTxnId,
    required this.receiptId,
    required this.version,
    required this.createdAt,
    required this.updatedAt,
    required this.items,
    required this.refunds,
    required this.events,
    required this.links,
    required this.totals,
    this.impactReceipts = const <AfterSalesImpactReceipt>[],
  });

  factory AfterSalesCase.fromJson(Map<String, dynamic> json) {
    final items = _listOfMaps(json['items']).map(AfterSalesItem.fromJson).toList(growable: false);
    final refunds = _listOfMaps(json['refunds']).map(AfterSalesRefund.fromJson).toList(growable: false);
    final events = _listOfMaps(json['events']).map(AfterSalesEvent.fromJson).toList(growable: false);
    final links = _listOfMaps(json['links']).map(AfterSalesLink.fromJson).toList(growable: false);
    final impactReceipts = _listOfMaps(json['impact_receipts'])
        .map(AfterSalesImpactReceipt.fromJson)
        .toList(growable: false);
    AfterSalesTotals totals;
    if (json['totals'] is Map) {
      totals = AfterSalesTotals.fromJson(_mapOf(json['totals']));
    } else {
      var refundable = 0;
      var refunded = 0;
      var remaining = 0;
      var settled = 0;
      for (final it in items) {
        refundable += it.refundableCents;
        refunded += it.refundedCents;
        remaining += it.remainingCents;
        if (it.isTerminal) settled += 1;
      }
      totals = AfterSalesTotals(
        itemCount: items.length,
        settledItemCount: settled,
        refundableCents: refundable,
        refundedCents: refunded,
        remainingCents: remaining,
      );
    }
    return AfterSalesCase(
      id: _text(json['id']) ?? '',
      ownerId: _text(json['owner_id']) ?? '',
      title: _text(json['title']) ?? '售后单',
      note: _text(json['note']),
      status: _text(json['status']) ?? 'open',
      deadline: _text(json['deadline']),
      sourceTxnId: _text(json['source_txn_id']),
      receiptId: _text(json['receipt_id']),
      version: _intOf(json['version']),
      createdAt: _text(json['created_at']) ?? '',
      updatedAt: _text(json['updated_at']) ?? '',
      items: items,
      refunds: refunds,
      events: events,
      links: links,
      impactReceipts: impactReceipts,
      totals: totals,
    );
  }

  bool get hasReturnItems => items.any((i) => i.isReturn);
  bool get isSettled => status == 'settled';

  AfterSalesItem? itemById(String id) {
    for (final it in items) {
      if (it.id == id) return it;
    }
    return null;
  }

  /// 某个条目在「改一处先看影响」里留下的全部回执（按服务端顺序）。
  List<AfterSalesImpactReceipt> impactReceiptsFor(String itemId) => impactReceipts
      .where((r) => r.itemId == itemId)
      .toList(growable: false);

  /// 已落地（成功或已确认无需改动）的库存处理动作。
  Set<String> handledImpactActions(String itemId) => impactReceipts
      .where((r) => r.itemId == itemId && (r.status == 'ok' || r.status == 'skipped'))
      .map((r) => r.action)
      .toSet();

  /// 寄回已成功、但当时勾选的库存处理尚未落地的动作：只重试这些，不重做寄回/退款。
  List<String> pendingImpactRetryActions(String itemId) {
    final handled = handledImpactActions(itemId);
    final chosen = <String>[];
    for (final r in impactReceipts) {
      if (r.itemId != itemId || r.action != 'return_shipped' || r.status != 'ok') continue;
      final arr = r.result?['options'];
      if (arr is List) {
        for (final a in arr) {
          if (a is String && !chosen.contains(a)) chosen.add(a);
        }
      }
    }
    return chosen
        .where((a) =>
            (a == 'adjust_inventory' || a == 'readd_shopping') &&
            !handled.contains(a))
        .toList(growable: false);
  }

  /// 本次寄回新增、还没被更正过的库存处理回执（更正只抵消这些原始差额）。
  List<AfterSalesImpactReceipt> correctableImpactReceipts(String itemId) {
    final rs = impactReceiptsFor(itemId);
    final corrected = rs
        .where((r) => r.sourceReceiptId != null)
        .map((r) => r.sourceReceiptId)
        .toSet();
    return rs
        .where((r) =>
            (r.action == 'adjust_inventory' || r.action == 'readd_shopping') &&
            r.status == 'ok' &&
            !corrected.contains(r.id))
        .toList(growable: false);
  }

  /// 时间线按「最新在前」展示（服务端原始顺序为从早到晚）。
  List<AfterSalesEvent> get timelineDesc {
    final out = List<AfterSalesEvent>.of(events);
    out.sort((a, b) {
      final byTime = b.occurredAt.compareTo(a.occurredAt);
      if (byTime != 0) return byTime;
      final byCreate = b.createdAt.compareTo(a.createdAt);
      if (byCreate != 0) return byCreate;
      return b.id.compareTo(a.id);
    });
    return out;
  }
}

/// 「改一处先看影响」逐项回执：每个选择、每次重试/更正各一条，客户端据此展示与决定可重试/可更正项。
class AfterSalesImpactReceipt {
  final String id;
  final String caseId;
  final String itemId;
  final String action;
  final String status;
  final Map<String, dynamic>? result;
  final String? sourceReceiptId;
  final String createdAt;
  final String updatedAt;

  const AfterSalesImpactReceipt({
    required this.id,
    required this.caseId,
    required this.itemId,
    required this.action,
    required this.status,
    required this.result,
    required this.sourceReceiptId,
    required this.createdAt,
    required this.updatedAt,
  });

  factory AfterSalesImpactReceipt.fromJson(Map<String, dynamic> json) => AfterSalesImpactReceipt(
        id: _text(json['id']) ?? '',
        caseId: _text(json['case_id']) ?? '',
        itemId: _text(json['item_id']) ?? '',
        action: _text(json['action']) ?? '',
        status: _text(json['status']) ?? '',
        result: json['result'] is Map ? _mapOf(json['result']) : null,
        sourceReceiptId: _text(json['source_receipt_id']),
        createdAt: _text(json['created_at']) ?? '',
        updatedAt: _text(json['updated_at']) ?? '',
      );

  String? get detail {
    final d = result?['detail'];
    return d is String ? d : null;
  }
}

class AfterSalesSummary {
  final int total;
  final int open;
  final int partiallySettled;
  final int settled;
  final int refundableCents;
  final int refundedCents;
  final int remainingCents;

  const AfterSalesSummary({
    this.total = 0,
    this.open = 0,
    this.partiallySettled = 0,
    this.settled = 0,
    this.refundableCents = 0,
    this.refundedCents = 0,
    this.remainingCents = 0,
  });

  factory AfterSalesSummary.fromJson(Map<String, dynamic> json) => AfterSalesSummary(
        total: json['total'] != null ? _intOf(json['total']) : _intOf(json['open']) + _intOf(json['partially_settled']) + _intOf(json['settled']),
        open: _intOf(json['open']),
        partiallySettled: _intOf(json['partially_settled']),
        settled: _intOf(json['settled']),
        refundableCents: _intOf(json['refundable_cents']),
        refundedCents: _intOf(json['refunded_cents']),
        remainingCents: _intOf(json['remaining_cents']),
      );
}

class AfterSalesListResult {
  final List<AfterSalesCase> items;
  final int count;
  final AfterSalesSummary summary;

  const AfterSalesListResult({required this.items, required this.count, required this.summary});

  factory AfterSalesListResult.fromJson(Map<String, dynamic> json) {
    final items = _listOfMaps(json['items']).map(AfterSalesCase.fromJson).toList(growable: false);
    return AfterSalesListResult(
      items: items,
      count: _intOf(json['count'], items.length),
      summary: json['summary'] is Map ? AfterSalesSummary.fromJson(_mapOf(json['summary'])) : const AfterSalesSummary(),
    );
  }
}

class AfterSalesRefundResult {
  final AfterSalesCase caseView;
  final AfterSalesRefund? refund;
  final bool idempotent;

  const AfterSalesRefundResult({required this.caseView, required this.refund, required this.idempotent});

  factory AfterSalesRefundResult.fromJson(Map<String, dynamic> json) {
    final refundJson = json['refund'];
    return AfterSalesRefundResult(
      caseView: AfterSalesCase.fromJson(json),
      refund: refundJson is Map ? AfterSalesRefund.fromJson(Map<String, dynamic>.from(refundJson)) : null,
      idempotent: _boolOf(json['idempotent']),
    );
  }
}

class AfterSalesReminder {
  final String key;
  final String kind;
  final String priority;
  final String caseId;
  final String itemId;
  final String message;
  final int remainingCents;

  const AfterSalesReminder({
    required this.key,
    required this.kind,
    required this.priority,
    required this.caseId,
    required this.itemId,
    required this.message,
    required this.remainingCents,
  });

  factory AfterSalesReminder.fromJson(Map<String, dynamic> json) => AfterSalesReminder(
        key: _text(json['key']) ?? '',
        kind: _text(json['kind']) ?? 'deadline',
        priority: _text(json['priority']) ?? 'upcoming',
        caseId: _text(json['case_id']) ?? '',
        itemId: _text(json['item_id']) ?? '',
        message: _text(json['message']) ?? '',
        remainingCents: _intOf(json['remaining_cents']),
      );
}

/* -------------------------------------------------------------------------- */
/*                          来源流水 / 退款到账流水选择                           */
/* -------------------------------------------------------------------------- */

bool _txnUsable(AppState state, Map<String, dynamic> tx) {
  final deleted = _text(tx['deleted_at']);
  if (deleted != null) return false;
  final confirm = _text(tx['confirm_status']);
  if (confirm != null && confirm != 'confirmed') return false;
  final me = (state.currentMember?['id'] ?? '').toString().trim();
  final owner = (tx['owner_id'] ?? '').toString().trim();
  if (me.isNotEmpty) {
    if (owner != me) return false;
  } else if (owner.isNotEmpty) {
    return false;
  }
  final id = _text(tx['id']);
  if (id == null) return false;
  final cents = centsFromYuanValue(tx['amount']);
  if (cents == null || cents <= 0) return false;
  final kind = _text(tx['kind']) ?? '';
  if (kind == 'transfer') return false;
  return true;
}

bool _isExpense(Map<String, dynamic> tx) => tx['type']?.toString() == 'expense';
bool _isRefundIncome(Map<String, dynamic> tx) =>
    tx['type']?.toString() == 'income' && tx['kind']?.toString() == 'refund';

int _occurredCompareDesc(Map<String, dynamic> a, Map<String, dynamic> b) {
  final ta = _text(a['occurred_at']) ?? '';
  final tb = _text(b['occurred_at']) ?? '';
  return tb.compareTo(ta);
}

/// 可作为售后来源的真实流水：本人、未删除、已确认（或未标确认状态）、金额 > 0；
/// 支出优先，其次「收入 + 退款」，最后其他收入；转账不算。
List<Map<String, dynamic>> afterSalesSourceTxns(AppState state) {
  final out = <Map<String, dynamic>>[];
  final seen = <String>{};
  for (final tx in state.transactions) {
    if (!_txnUsable(state, tx)) continue;
    // 下拉框的 value 必须唯一：同一 id 只保留第一条。
    if (seen.add(tx['id'].toString())) out.add(tx);
  }
  int rank(Map<String, dynamic> tx) {
    if (_isExpense(tx)) return 0;
    if (_isRefundIncome(tx)) return 1;
    if (tx['type']?.toString() == 'income') return 2;
    return 3;
  }

  out.sort((a, b) {
    final byRank = rank(a).compareTo(rank(b));
    if (byRank != 0) return byRank;
    return _occurredCompareDesc(a, b);
  });
  return out;
}

/// 可挂在退款记录上的真实到账流水：本人、收入且 kind = refund。
/// 服务端会再校验一次；不满足时请不要传 txn_id。
List<Map<String, dynamic>> afterSalesRefundTxns(AppState state) {
  final out = <Map<String, dynamic>>[];
  final seen = <String>{};
  for (final tx in state.transactions) {
    if (!_txnUsable(state, tx)) continue;
    if (!_isRefundIncome(tx)) continue;
    if (seen.add(tx['id'].toString())) out.add(tx);
  }
  out.sort(_occurredCompareDesc);
  return out;
}

String afterSalesTxnTitle(Map<String, dynamic> tx) {
  return _text(tx['note']) ?? _text(tx['counterparty']) ?? _text(tx['category']) ?? '未命名交易';
}

/// 下拉/列表显示的流水文案：`支出 · ¥199.00 · 名称 · 2026-12-01`。
String afterSalesTxnLabel(Map<String, dynamic> tx) {
  final type = tx['type']?.toString() ?? '';
  final kind = tx['kind']?.toString() ?? '';
  String typeLabel;
  if (type == 'expense') {
    typeLabel = '支出';
  } else if (type == 'income') {
    typeLabel = kind == 'refund' ? '退款收入' : '收入';
  } else {
    typeLabel = type.isEmpty ? '交易' : type;
  }
  final cents = centsFromYuanValue(tx['amount']) ?? 0;
  final date = formatLocalDate(tx['occurred_at']?.toString());
  final title = afterSalesTxnTitle(tx);
  final parts = <String>[typeLabel, formatCents(cents), title];
  if (date.isNotEmpty) parts.add(date);
  return parts.join(' · ');
}

/// 设备本地随机键：时间戳（36 进制）+ 随机数，不依赖 uuid 包。
/// 仅用于退款提交的幂等键；同一笔重试必须复用同一个 key。
String newIdempotencyKey([math.Random? random]) {
  final rnd = random ?? math.Random.secure();
  final ts = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
  final a = rnd.nextInt(0x7fffffff).toRadixString(36);
  final b = rnd.nextInt(0x7fffffff).toRadixString(36);
  return 'as-$ts-$a$b';
}
