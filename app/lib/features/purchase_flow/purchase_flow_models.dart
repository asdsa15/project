// 本次购物（purchase flow）客户端模型与纯函数。
//
// 所有金额字段都使用「分」的整数（subtotal_cents / paid_cents / ...）；界面输入
// 的「元」文本只在 parseYuanToCents 里做整数运算转换为分，不用 double 表示钱。
// 服务端契约见 server/src/lib/purchase-flow.ts（不要凭空扩展字段）。

import 'dart:convert';

/// 服务端允许的单笔金额上限（1 亿元，单位分）。
const int kPurchaseFlowMaxCents = 10000000000;

/// 小票入账步骤的固定顺序（与 RECEIPT_STEPS 一致）。
const List<String> kPurchaseReceiptSteps = <String>[
  'transaction',
  'shopping',
  'pantry',
  'prices',
];

String purchaseStepLabel(String step) {
  switch (step) {
    case 'transaction':
      return '记一笔账';
    case 'shopping':
      return '回写购物清单';
    case 'pantry':
      return '食材入库';
    case 'prices':
      return '记录价格';
  }
  return step;
}

String purchaseStepHint(String step) {
  switch (step) {
    case 'transaction':
      return '在账本里新增或关联一笔支出';
    case 'shopping':
      return '把买到 / 没买够的数量写回购物清单';
    case 'pantry':
      return '把标记为食材的商品放进库存';
    case 'prices':
      return '把填了价格的小票明细记为价格记录';
  }
  return '';
}

// ---------------------------------------------------------------------------
// 金额 / 数量 纯函数
// ---------------------------------------------------------------------------

/// 把整数「分」格式化为人民币文本：`3860` → `¥38.60`。
String formatCents(int cents) {
  final negative = cents < 0;
  final abs = cents.abs();
  final whole = abs ~/ 100;
  final frac = (abs % 100).toString().padLeft(2, '0');
  return '${negative ? '-' : ''}¥$whole.$frac';
}

/// 把「元」输入解析为整数「分」；非法、空白、负数或超过上限返回 null。
///
/// 支持 `12`、`12.5`、`12.50`、`1,234.50`、`¥12.50`。不接受超过两位小数。
int? parseYuanToCents(String raw) {
  var text = raw.trim().replaceAll(',', '').replaceAll('，', '');
  if (text.startsWith('¥') || text.startsWith('￥')) {
    text = text.substring(1).trim();
  }
  if (text.isEmpty) return null;
  final match = RegExp(r'^(\d+)(?:\.(\d{1,2}))?$').firstMatch(text);
  if (match == null) return null;
  final whole = int.tryParse(match.group(1)!);
  if (whole == null) return null;
  final fracText = match.group(2) ?? '';
  final frac = int.parse(fracText.padRight(2, '0'));
  final cents = whole * 100 + frac;
  if (cents > kPurchaseFlowMaxCents) return null;
  return cents;
}

/// 金额输入框的校验文案；合法返回 null。
String? yuanInputError(
  String raw, {
  required String label,
  bool allowEmpty = true,
}) {
  if (raw.trim().isEmpty) {
    return allowEmpty ? null : '请填写$label';
  }
  if (parseYuanToCents(raw) == null) {
    return '$label格式不对：请输入数字，最多两位小数';
  }
  return null;
}

/// 与小票校验同口径的「应付」：商品小计 - 优惠 + 附加费（小计未知返回 null）。
int? expectedPaidCents({
  required int? subtotalCents,
  required int discountCents,
  required int surchargeCents,
}) {
  if (subtotalCents == null) return null;
  return subtotalCents - discountCents + surchargeCents;
}

/// 数量文本里的单位后缀：`2盒` → `盒`，`1.5 kg` → `kg`，纯数字 → 空串。
String qtySuffixOf(String? qtyText) {
  if (qtyText == null) return '';
  final m = RegExp(r'^\s*\d+(?:\.\d+)?\s*(.*)$').firstMatch(qtyText);
  if (m == null) return '';
  return m.group(1)?.trim() ?? '';
}

/// 从数量文本（`2盒` / `1.5` / `500g`）取数量前缀；取不到用 [fallback]。
num parseQuantity(dynamic raw, {num fallback = 0}) {
  if (raw is num) {
    return raw.isFinite && raw > 0 ? raw : fallback;
  }
  if (raw is String) {
    final m = RegExp(r'^\s*(\d+(?:\.\d+)?)').firstMatch(raw);
    if (m != null) {
      final v = num.tryParse(m.group(1)!);
      if (v != null && v > 0) return v;
    }
  }
  return fallback;
}

/// 数量显示：最多三位小数，去掉无意义的尾随 0。
String formatQty(num value) {
  if (!value.isFinite) return '0';
  final rounded = (value * 1000).round() / 1000;
  if (rounded == rounded.roundToDouble()) return rounded.round().toString();
  var s = rounded.toStringAsFixed(3);
  s = s.replaceFirst(RegExp(r'0+$'), '');
  s = s.replaceFirst(RegExp(r'\.$'), '');
  return s;
}

String formatQtyWithSuffix(num qty, String? qtyText) =>
    '${formatQty(qty)}${qtySuffixOf(qtyText)}';

/// 最多三位小数的正数量文本校验（用于「买了多少」输入框）。
String? qtyInputError(
  String raw, {
  required String label,
  bool allowZero = true,
}) {
  final text = raw.trim();
  if (text.isEmpty) return allowZero ? null : '请填写$label';
  final v = num.tryParse(text);
  if (v == null || !v.isFinite || v < 0) return '$label请输入不小于 0 的数字';
  final scaled = v * 1000;
  if ((scaled - scaled.roundToDouble()).abs() > 1e-6) {
    return '$label最多保留三位小数';
  }
  return null;
}

// ---------------------------------------------------------------------------
// 状态枚举与文案
// ---------------------------------------------------------------------------

enum ReceiptStatus { draft, partial, committed, undone, unknown }

ReceiptStatus receiptStatusFrom(String? raw) {
  switch (raw) {
    case 'draft':
      return ReceiptStatus.draft;
    case 'partial':
      return ReceiptStatus.partial;
    case 'committed':
      return ReceiptStatus.committed;
    case 'undone':
      return ReceiptStatus.undone;
  }
  return ReceiptStatus.unknown;
}

String receiptStatusLabel(ReceiptStatus status) {
  switch (status) {
    case ReceiptStatus.draft:
      return '待入账';
    case ReceiptStatus.partial:
      return '部分完成';
    case ReceiptStatus.committed:
      return '已入账';
    case ReceiptStatus.undone:
      return '已撤销';
    case ReceiptStatus.unknown:
      return '状态未知';
  }
}

enum RunItemStatus {
  planned,
  bought,
  partial,
  remaining,
  substitute,
  extra,
  unknown,
}

RunItemStatus runItemStatusFrom(String? raw) {
  switch (raw) {
    case 'planned':
      return RunItemStatus.planned;
    case 'bought':
      return RunItemStatus.bought;
    case 'partial':
      return RunItemStatus.partial;
    case 'remaining':
      return RunItemStatus.remaining;
    case 'substitute':
      return RunItemStatus.substitute;
    case 'extra':
      return RunItemStatus.extra;
  }
  return RunItemStatus.unknown;
}

String runItemStatusLabel(RunItemStatus status) {
  switch (status) {
    case RunItemStatus.planned:
      return '计划中';
    case RunItemStatus.bought:
      return '已买';
    case RunItemStatus.partial:
      return '还差一些';
    case RunItemStatus.remaining:
      return '仍缺';
    case RunItemStatus.substitute:
      return '替代品';
    case RunItemStatus.extra:
      return '临时加购';
    case RunItemStatus.unknown:
      return '未知';
  }
}

enum ShoppingRunStatus { open, matched, undone, unknown }

ShoppingRunStatus shoppingRunStatusFrom(String? raw) {
  switch (raw) {
    case 'open':
      return ShoppingRunStatus.open;
    case 'matched':
      return ShoppingRunStatus.matched;
    case 'undone':
      return ShoppingRunStatus.undone;
  }
  return ShoppingRunStatus.unknown;
}

String shoppingRunStatusLabel(ShoppingRunStatus status) {
  switch (status) {
    case ShoppingRunStatus.open:
      return '进行中';
    case ShoppingRunStatus.matched:
      return '已确认';
    case ShoppingRunStatus.undone:
      return '已撤销';
    case ShoppingRunStatus.unknown:
      return '状态未知';
  }
}

// ---------------------------------------------------------------------------
// JSON 小工具
// ---------------------------------------------------------------------------

Map<String, dynamic> asMap(dynamic value) {
  if (value is Map) {
    return value.map((k, v) => MapEntry(k.toString(), v));
  }
  return <String, dynamic>{};
}

List<dynamic> asList(dynamic value) {
  if (value is List) return value;
  return const <dynamic>[];
}

String asString(dynamic value, {String fallback = ''}) {
  if (value == null) return fallback;
  return value.toString();
}

String? asNullableString(dynamic value) {
  if (value == null) return null;
  final text = value.toString();
  return text.isEmpty ? null : text;
}

int asInt(dynamic value, {int fallback = 0}) {
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse('${value ?? ''}') ?? fallback;
}

int? asIntOrNull(dynamic value) {
  if (value == null) return null;
  if (value is int) return value;
  if (value is num) return value.toInt();
  return int.tryParse(value.toString());
}

num asNum(dynamic value, {num fallback = 0}) {
  if (value is num) return value;
  return num.tryParse('${value ?? ''}') ?? fallback;
}

num? asNumOrNull(dynamic value) {
  if (value == null) return null;
  if (value is num) return value;
  return num.tryParse(value.toString());
}

bool asBool(dynamic value, {bool fallback = false}) {
  if (value is bool) return value;
  if (value is num) return value != 0;
  final text = value?.toString().trim().toLowerCase();
  if (text == 'true' || text == '1' || text == 'yes') return true;
  if (text == 'false' || text == '0' || text == 'no') return false;
  return fallback;
}

List<String> asStringList(dynamic value) => <String>[
  for (final v in asList(value))
    if (v != null) v.toString(),
];

// ---------------------------------------------------------------------------
// 小票
// ---------------------------------------------------------------------------

class PurchaseIssue {
  const PurchaseIssue({
    required this.code,
    required this.message,
    this.expectedPaidCents,
    this.diffCents,
  });

  final String code;
  final String message;
  final int? expectedPaidCents;
  final int? diffCents;

  factory PurchaseIssue.fromJson(dynamic raw) {
    final j = asMap(raw);
    return PurchaseIssue(
      code: asString(j['code']),
      message: asString(j['message']),
      expectedPaidCents: asIntOrNull(j['expected_paid_cents']),
      diffCents: asIntOrNull(j['diff_cents']),
    );
  }

  /// 面向用户的提示：服务端 message 是中文时直接用；否则按 code 兜底。
  String get displayText {
    if (message.trim().isNotEmpty) return message.trim();
    return issueCodeLabel(code);
  }
}

String issueCodeLabel(String code) {
  switch (code) {
    case 'amount_mismatch':
      return '小票金额对不上：小计 - 优惠 + 附加费 与实付不一致';
    case 'invalid_cents':
      return '金额必须是整数「分」';
    case 'invalid_items':
      return '小票商品明细不完整';
    case 'invalid_qty':
      return '商品数量必须大于 0';
    case 'invalid_lines':
      return '购买明细格式不对';
    case 'invalid_payload':
      return '提交内容格式不对';
    case 'invalid_receipt_id':
      return '小票凭证号无效';
    case 'invalid_transaction_choice':
      return '记账方式无效，请重新选择';
    case 'receipt_payload_conflict':
      return '同一张小票凭证号已保存了不同内容';
    case 'transaction_already_linked':
      return '对应的交易已被另一张小票关联';
    case 'run_not_open':
      return '这次购物清单已经确认或已撤销，不能再入账';
    case 'run_undone':
      return '这次购物清单已撤销，不能再入账';
    case 'run_not_found':
      return '找不到这次购物清单';
    case 'run_already_matched':
      return '这次购物清单已经确认过了';
    case 'version_conflict':
      return '数据已被更新，请刷新后重试';
    case 'undo_conflict':
      return '撤销时发现关联数据已变化';
    case 'receipt_undone':
      return '这张小票已撤销，不能再撤销或继续提交';
    case 'receipt_not_found':
      return '找不到这张小票，或无权查看';
    case 'receipt_transaction_candidates':
      return '存在多笔同额同日交易候选，需要选择如何记账';
    case 'shopping_item_not_found':
    case 'shopping_item_already_done':
    case 'shopping_item_claimed_by_other':
      return '购物清单项已变化，请刷新后重选';
    case 'receipt_has_undone_steps':
      return '这张小票有已撤销的步骤，不能再继续入账';
  }
  return code.isEmpty ? '操作没有成功' : '操作没有成功（$code）';
}

class ReceiptAmounts {
  const ReceiptAmounts({
    required this.ok,
    required this.subtotalCents,
    required this.discountCents,
    required this.surchargeCents,
    required this.paidCents,
    required this.expectedPaidCents,
    required this.diffCents,
    required this.issues,
    required this.warnings,
  });

  final bool ok;
  final int? subtotalCents;
  final int discountCents;
  final int surchargeCents;
  final int paidCents;
  final int? expectedPaidCents;
  final int? diffCents;
  final List<PurchaseIssue> issues;
  final List<String> warnings;

  factory ReceiptAmounts.fromJson(dynamic raw) {
    final j = asMap(raw);
    return ReceiptAmounts(
      ok: asBool(j['ok'], fallback: true),
      subtotalCents: asIntOrNull(j['subtotal_cents']),
      discountCents: asInt(j['discount_cents']),
      surchargeCents: asInt(j['surcharge_cents']),
      paidCents: asInt(j['paid_cents']),
      expectedPaidCents: asIntOrNull(j['expected_paid_cents']),
      diffCents: asIntOrNull(j['diff_cents']),
      issues: <PurchaseIssue>[
        for (final issue in asList(j['issues'])) PurchaseIssue.fromJson(issue),
      ],
      warnings: asStringList(j['warnings']),
    );
  }

  static const ReceiptAmounts empty = ReceiptAmounts(
    ok: true,
    subtotalCents: null,
    discountCents: 0,
    surchargeCents: 0,
    paidCents: 0,
    expectedPaidCents: null,
    diffCents: null,
    issues: <PurchaseIssue>[],
    warnings: <String>[],
  );

  /// 非阻断的提醒文案（服务端 warnings 多为机器码，这里给出可读版本）。
  List<String> get warningTexts {
    final out = <String>[];
    for (final w in warnings) {
      if (w == 'subtotal_unknown') {
        out.add('没有填写商品小计：仍可入账，但无法自动校验分项合计');
      } else if (w == 'items_amounts_unknown') {
        out.add('没有填写任何商品的价格，价格记录步骤会跳过');
      } else if (w == 'items_amounts_partial') {
        out.add('只有部分商品填了价格，分项合计可能不完整');
      } else if (w == 'discount_without_subtotal') {
        out.add('填了优惠但没有填商品小计，优惠不会被校验');
      } else if (w == 'surcharge_without_subtotal') {
        out.add('填了附加费但没有填商品小计，附加费不会被校验');
      } else if (w.startsWith('items_sum_mismatch')) {
        out.add('商品金额合计与商品小计不一致，请核对（不会阻止入账）');
      } else if (w.isNotEmpty) {
        out.add(w);
      }
    }
    return out;
  }
}

class ReceiptStepState {
  const ReceiptStepState({
    required this.step,
    required this.status,
    required this.attempts,
    required this.result,
    required this.errorCode,
    required this.errorMessage,
    required this.updatedAt,
  });

  final String step;

  /// pending / ok / failed / undone
  final String status;
  final int attempts;
  final Map<String, dynamic>? result;
  final String? errorCode;
  final String? errorMessage;
  final String? updatedAt;

  factory ReceiptStepState.fromJson(String step, dynamic raw) {
    final j = asMap(raw);
    final error = asMap(j['error']);
    return ReceiptStepState(
      step: step,
      status: asString(j['status'], fallback: 'pending'),
      attempts: asInt(j['attempts']),
      result: j['result'] == null ? null : asMap(j['result']),
      errorCode: asNullableString(error['code'] ?? j['error_code']),
      errorMessage: asNullableString(error['message'] ?? j['error_message']),
      updatedAt: asNullableString(j['updated_at']),
    );
  }

  static ReceiptStepState missing(String step) => ReceiptStepState(
    step: step,
    status: 'pending',
    attempts: 0,
    result: null,
    errorCode: null,
    errorMessage: null,
    updatedAt: null,
  );

  bool get isOk => status == 'ok';
  bool get isFailed => status == 'failed';
  bool get isPending => status == 'pending';
  bool get isUndone => status == 'undone';
}

/// 某个步骤的状态投影（纯函数结果，供列表与测试共用）。
class ReceiptStepLine {
  const ReceiptStepLine({
    required this.step,
    required this.label,
    required this.hint,
    required this.statusWire,
    required this.stateLabel,
    required this.detail,
    required this.attempts,
  });

  final String step;
  final String label;
  final String hint;
  final String statusWire;
  final String stateLabel;
  final String detail;
  final int attempts;

  bool get isOk => statusWire == 'ok';
  bool get isFailed => statusWire == 'failed';
  bool get isPending => statusWire == 'pending';
  bool get isUndone => statusWire == 'undone';
  bool get needsAttention => isFailed || isPending;
}

String _stepOkDetail(ReceiptStepState state) {
  final result = state.result ?? const <String, dynamic>{};
  final action = asString(result['action']);
  final count = asInt(result['count']);
  switch (state.step) {
    case 'transaction':
      if (action == 'linked') return '已关联到已有账单';
      if (action == 'created') return '已记入一笔新账单';
      if (action == 'skipped') return '无需新增账单';
      return '账单步骤已完成';
    case 'shopping':
      return count > 0 ? '已更新 $count 项购物清单' : '购物清单已更新';
    case 'pantry':
      return count > 0 ? '已放入库存 $count 项' : '库存无需新增';
    case 'prices':
      return count > 0 ? '已记录 $count 条价格' : '没有需要记录的价格';
  }
  return '已完成';
}

String _stepFailureDetail(ReceiptStepState state) {
  final fromError = state.errorMessage?.trim() ?? '';
  if (fromError.isNotEmpty) return fromError;
  final resultError = asMap(state.result?['error']);
  final fromResult = asString(resultError['message']).trim();
  if (fromResult.isNotEmpty) return fromResult;
  return issueCodeLabel(state.errorCode ?? '');
}

/// 把单个步骤状态投影成界面可展示的标签与说明。
ReceiptStepLine projectReceiptStep(ReceiptStepState state) {
  String stateLabel;
  String detail;
  switch (state.status) {
    case 'ok':
      stateLabel = '已完成';
      detail = _stepOkDetail(state);
      break;
    case 'failed':
      stateLabel = '失败';
      detail = _stepFailureDetail(state);
      break;
    case 'undone':
      stateLabel = '已撤销';
      detail = '这一步的写入已经撤回';
      break;
    case 'pending':
      stateLabel = '待处理';
      detail = state.attempts > 0 ? '上次尝试未完成，可重试' : '等待提交';
      break;
    default:
      stateLabel = state.status.isEmpty ? '待处理' : state.status;
      detail = '状态未知，可刷新查看服务端结果';
  }
  return ReceiptStepLine(
    step: state.step,
    label: purchaseStepLabel(state.step),
    hint: purchaseStepHint(state.step),
    statusWire: state.status,
    stateLabel: stateLabel,
    detail: detail,
    attempts: state.attempts,
  );
}

class PurchaseReceipt {
  const PurchaseReceipt({
    required this.receiptId,
    required this.status,
    required this.version,
    required this.payload,
    required this.amounts,
    required this.steps,
    required this.completedSteps,
    required this.pendingSteps,
    required this.failedSteps,
    required this.undoneSteps,
    required this.txnId,
    required this.runId,
    required this.createdAt,
    required this.updatedAt,
    required this.committedAt,
    required this.undoneAt,
    required this.idempotent,
  });

  final String receiptId;
  final String status;
  final int version;
  final Map<String, dynamic> payload;
  final ReceiptAmounts amounts;
  final Map<String, ReceiptStepState> steps;
  final List<String> completedSteps;
  final List<String> pendingSteps;
  final List<String> failedSteps;
  final List<String> undoneSteps;
  final String? txnId;
  final String? runId;
  final String? createdAt;
  final String? updatedAt;
  final String? committedAt;
  final String? undoneAt;
  final bool idempotent;

  factory PurchaseReceipt.fromJson(dynamic raw) {
    final j = asMap(raw);
    final rawSteps = asMap(j['steps']);
    final steps = <String, ReceiptStepState>{};
    for (final step in kPurchaseReceiptSteps) {
      steps[step] = ReceiptStepState.fromJson(step, rawSteps[step]);
    }
    final amountsRaw = j['amounts'];
    return PurchaseReceipt(
      receiptId: asString(j['receipt_id']),
      status: asString(j['status'], fallback: 'unknown'),
      version: asInt(j['version']),
      payload: asMap(j['payload']),
      amounts: amountsRaw == null
          ? ReceiptAmounts.empty
          : ReceiptAmounts.fromJson(amountsRaw),
      steps: steps,
      completedSteps: asStringList(j['completed_steps']),
      pendingSteps: asStringList(j['pending_steps']),
      failedSteps: asStringList(j['failed_steps']),
      undoneSteps: asStringList(j['undone_steps']),
      txnId: asNullableString(j['txn_id']),
      runId: asNullableString(j['run_id']),
      createdAt: asNullableString(j['created_at']),
      updatedAt: asNullableString(j['updated_at']),
      committedAt: asNullableString(j['committed_at']),
      undoneAt: asNullableString(j['undone_at']),
      idempotent: asBool(j['idempotent']),
    );
  }

  String? get _merchant {
    final m = asString(payload['merchant']).trim();
    return m.isEmpty ? null : m;
  }

  /// 顶部展示用的商户名（服务端未返回时用占位文案）。
  String get merchantLabel => _merchant ?? '未填写商户';

  int get paidCents =>
      asIntOrNull(
        amounts.paidCents > 0 ? amounts.paidCents : payload['paid_cents'],
      ) ??
      0;

  List<Map<String, dynamic>> get payloadItems => <Map<String, dynamic>>[
    for (final it in asList(payload['items'])) asMap(it),
  ];

  ReceiptStatus get receiptStatus => receiptStatusFrom(status);

  List<ReceiptStepState> get orderedSteps => <ReceiptStepState>[
    for (final step in kPurchaseReceiptSteps)
      steps[step] ?? ReceiptStepState.missing(step),
  ];

  /// 需要（重新）提交的步骤：失败 + 尚未执行；保持服务端步骤顺序。
  List<String> get retryableSteps {
    final out = <String>[];
    for (final step in kPurchaseReceiptSteps) {
      if (failedSteps.contains(step) || pendingSteps.contains(step)) {
        out.add(step);
      }
    }
    return out;
  }

  /// 只有未入账完成、且还有失败/待处理步骤的小票才可重试。
  ///
  /// 已有步骤被单独撤销的小票不能再续提（服务端 409 receipt_has_undone_steps），
  /// 需要重新开始一张新小票；这里提前拦住，避免必然失败的提交。
  bool get canRetry {
    if (status == 'partial' || status == 'draft') {
      if (undoneSteps.isNotEmpty) return false;
      return retryableSteps.isNotEmpty;
    }
    return false;
  }

  /// 至少有一个成功步骤才可撤销（已撤销的不能再撤）。
  bool get canUndo {
    if (status == 'undone') return false;
    return completedSteps.isNotEmpty;
  }

  /// 结果页顶部结论。
  String get outcomeHeadline {
    switch (receiptStatus) {
      case ReceiptStatus.committed:
        return '这次购物已经入账';
      case ReceiptStatus.partial:
        final n = retryableSteps.length;
        return '部分完成，还有 $n 个步骤需要处理';
      case ReceiptStatus.draft:
        return '小票已保存，还没有完成入账';
      case ReceiptStatus.undone:
        return '这次入账已撤销';
      case ReceiptStatus.unknown:
        return '小票状态待确认';
    }
  }
}

class TransactionCandidate {
  const TransactionCandidate({
    required this.id,
    required this.amountCents,
    required this.occurredAt,
    required this.note,
    required this.counterparty,
    required this.claimedByReceiptId,
  });

  final String id;
  final int? amountCents;
  final String occurredAt;
  final String note;
  final String counterparty;
  final String? claimedByReceiptId;

  factory TransactionCandidate.fromJson(dynamic raw) {
    final j = asMap(raw);
    return TransactionCandidate(
      id: asString(j['id'] ?? j['transaction_id']),
      amountCents: asIntOrNull(j['amount'] ?? j['amount_cents']),
      occurredAt: asString(j['occurred_at']),
      note: asString(j['note']),
      counterparty: asString(j['counterparty']),
      claimedByReceiptId: asNullableString(j['claimed_by_receipt_id']),
    );
  }

  /// 界面展示备注：优先商户/备注，再退回交易号。
  String get displayLabel {
    final parts = <String>[];
    if (note.trim().isNotEmpty) parts.add(note.trim());
    if (counterparty.trim().isNotEmpty) parts.add(counterparty.trim());
    if (parts.isEmpty) {
      parts.add('交易 ${id.length > 8 ? id.substring(0, 8) : id}');
    }
    return parts.join(' · ');
  }
}

class PendingPaymentEvent {
  const PendingPaymentEvent({
    required this.id,
    required this.amountCents,
    required this.occurredAt,
    required this.merchant,
  });

  final String id;
  final int amountCents;
  final String occurredAt;
  final String? merchant;

  factory PendingPaymentEvent.fromJson(dynamic raw) {
    final j = asMap(raw);
    return PendingPaymentEvent(
      id: asString(j['id']),
      amountCents: asInt(j['amount_cents']),
      occurredAt: asString(j['occurred_at']),
      merchant: asNullableString(j['merchant']),
    );
  }
}

class PurchasePreview {
  const PurchasePreview({
    required this.receiptId,
    required this.ok,
    required this.saved,
    required this.idempotent,
    required this.draft,
    required this.issues,
    required this.warnings,
    required this.amounts,
    required this.payload,
    required this.payloadHash,
    required this.steps,
    required this.version,
    required this.status,
    required this.transactionCandidates,
    required this.pendingPaymentEvents,
    required this.receipt,
    required this.runId,
    required this.runStatus,
    required this.runVersion,
  });

  final String receiptId;
  final bool ok;
  final bool saved;
  final bool idempotent;
  final bool draft;
  final List<PurchaseIssue> issues;
  final List<String> warnings;
  final ReceiptAmounts amounts;

  /// 服务端规范化后的完整 cents payload —— 提交时原样使用它，保证重试哈希一致。
  final Map<String, dynamic> payload;
  final String payloadHash;
  final List<String> steps;
  final int? version;
  final String? status;
  final List<TransactionCandidate> transactionCandidates;
  final List<PendingPaymentEvent> pendingPaymentEvents;
  final PurchaseReceipt? receipt;
  final String? runId;
  final String? runStatus;
  final int? runVersion;

  factory PurchasePreview.fromJson(dynamic raw) {
    final j = asMap(raw);
    final receiptRaw = j['receipt'];
    final run = asMap(j['run']);
    return PurchasePreview(
      receiptId: asString(j['receipt_id']),
      ok: asBool(j['ok']),
      saved: asBool(j['saved']),
      idempotent: asBool(j['idempotent']),
      draft: asBool(j['draft']),
      issues: <PurchaseIssue>[
        for (final issue in asList(j['issues'])) PurchaseIssue.fromJson(issue),
      ],
      warnings: asStringList(j['warnings']),
      amounts: ReceiptAmounts.fromJson(j['amounts']),
      payload: asMap(j['payload']),
      payloadHash: asString(j['payload_hash']),
      steps: asStringList(j['steps']),
      version: asIntOrNull(j['version']),
      status: asNullableString(j['status']),
      transactionCandidates: <TransactionCandidate>[
        for (final c in asList(j['transaction_candidates']))
          TransactionCandidate.fromJson(c),
      ],
      pendingPaymentEvents: <PendingPaymentEvent>[
        for (final e in asList(j['pending_payment_events']))
          PendingPaymentEvent.fromJson(e),
      ],
      receipt: receiptRaw == null ? null : PurchaseReceipt.fromJson(receiptRaw),
      runId: asNullableString(run['id'] ?? j['run_id']),
      runStatus: asNullableString(run['status']),
      runVersion: asIntOrNull(run['version']),
    );
  }

  /// 合并展示问题：服务端 issues 优先，空时退回 amounts.issues。
  List<PurchaseIssue> get allIssues =>
      issues.isNotEmpty ? issues : amounts.issues;

  List<String> get warningTexts => amounts.warningTexts;
}

// ---------------------------------------------------------------------------
// 购物清单与小票的请求草稿（纯数据 → JSON 映射，便于单测）
// ---------------------------------------------------------------------------

Map<String, dynamic> buildCreateRunBody({
  required String title,
  required List<String> shoppingItemIds,
}) {
  final trimmed = title.trim();
  return <String, dynamic>{
    if (trimmed.isNotEmpty) 'title': trimmed,
    'items': <Map<String, dynamic>>[
      for (final id in shoppingItemIds)
        <String, dynamic>{'shopping_item_id': id},
    ],
  };
}

class MatchLineDraft {
  const MatchLineDraft({
    required this.title,
    required this.qty,
    this.shoppingItemId,
    this.substituteForShoppingItemId,
  });

  final String title;
  final num qty;
  final String? shoppingItemId;
  final String? substituteForShoppingItemId;

  Map<String, dynamic> toJson() {
    final shopping = shoppingItemId?.trim() ?? '';
    final substitute = substituteForShoppingItemId?.trim() ?? '';
    return <String, dynamic>{
      'title': title.trim(),
      'qty': qty,
      if (shopping.isNotEmpty) 'shopping_item_id': shopping,
      if (substitute.isNotEmpty) 'substitute_for_shopping_item_id': substitute,
    };
  }
}

Map<String, dynamic> buildMatchBody({
  required int expectedVersion,
  required List<MatchLineDraft> lines,
  bool releaseRemainingClaims = false,
  List<String> releaseItemIds = const <String>[],
  String? receiptId,
}) {
  final rid = receiptId?.trim() ?? '';
  return <String, dynamic>{
    'expected_version': expectedVersion,
    'lines': <Map<String, dynamic>>[for (final line in lines) line.toJson()],
    'release_remaining_claims': releaseRemainingClaims,
    if (releaseItemIds.isNotEmpty) 'release_item_ids': releaseItemIds,
    if (rid.isNotEmpty) 'receipt_id': rid,
  };
}

class ReceiptLineDraft {
  const ReceiptLineDraft({
    required this.name,
    required this.qty,
    this.unit,
    this.unitPriceCents,
    this.lineTotalCents,
    this.isFood = true,
    this.savePantry = true,
    this.recordPrice = true,
    this.estShelfDays,
    this.priceNote,
    this.shoppingItemId,
    this.substituteForShoppingItemId,
  });

  final String name;
  final String qty;
  final String? unit;
  final int? unitPriceCents;
  final int? lineTotalCents;
  final bool isFood;
  final bool savePantry;
  final bool recordPrice;
  final int? estShelfDays;
  final String? priceNote;
  final String? shoppingItemId;
  final String? substituteForShoppingItemId;

  Map<String, dynamic> toPayload() {
    final shopping = shoppingItemId?.trim() ?? '';
    final substitute = substituteForShoppingItemId?.trim() ?? '';
    return <String, dynamic>{
      'name': name.trim(),
      'qty': qty.trim().isEmpty ? '1' : qty.trim(),
      'unit': unit,
      'unit_price_cents': unitPriceCents,
      'line_total_cents': lineTotalCents,
      'is_food': isFood,
      'est_shelf_days': estShelfDays,
      'selected': true,
      'save_pantry': isFood && savePantry,
      'record_price': recordPrice,
      'price_note': priceNote,
      'discount_allocated': false,
      'category': null,
      'shopping_item_id': shopping.isEmpty ? null : shopping,
      'substitute_for_shopping_item_id': substitute.isEmpty ? null : substitute,
    };
  }
}

class ReceiptPayloadDraft {
  const ReceiptPayloadDraft({
    required this.receiptId,
    required this.occurredAt,
    required this.paidCents,
    required this.items,
    this.merchant,
    this.subtotalCents,
    this.discountCents = 0,
    this.surchargeCents = 0,
    this.note,
    this.runId,
    this.releaseRemainingClaims = false,
    this.releaseItemIds = const <String>[],
  });

  final String receiptId;
  final String occurredAt;
  final int paidCents;
  final List<ReceiptLineDraft> items;
  final String? merchant;
  final int? subtotalCents;
  final int discountCents;
  final int surchargeCents;
  final String? note;
  final String? runId;
  final bool releaseRemainingClaims;
  final List<String> releaseItemIds;

  Map<String, dynamic> toJson() {
    final m = merchant?.trim() ?? '';
    final n = note?.trim() ?? '';
    final rid = runId?.trim() ?? '';
    return <String, dynamic>{
      'receipt_id': receiptId,
      'merchant': m.isEmpty ? null : m,
      'occurred_at': occurredAt,
      'subtotal_cents': subtotalCents,
      'discount_cents': discountCents,
      'surcharge_cents': surchargeCents,
      'paid_cents': paidCents,
      'items': <Map<String, dynamic>>[for (final it in items) it.toPayload()],
      'matched_payment_event_id': null,
      'matched_shopping_ids': const <String>[],
      'receipt_url': null,
      'note': n.isEmpty ? null : n,
      'category': null,
      'run_id': rid.isEmpty ? null : rid,
      'ai_batch_id': null,
      'ai_sub_item_ids': null,
      'release_remaining_claims': releaseRemainingClaims,
      'release_item_ids': releaseItemIds,
    };
  }
}

// ---------------------------------------------------------------------------
// 购物计划（run）
// ---------------------------------------------------------------------------

class RunItem {
  const RunItem({
    required this.id,
    required this.kind,
    required this.shoppingItemId,
    required this.title,
    required this.qtyText,
    required this.unit,
    required this.plannedQty,
    required this.purchasedQty,
    required this.substituteQty,
    required this.remainingQty,
    required this.status,
    required this.claimReleased,
    required this.claimedBy,
  });

  final String id;
  final String kind;
  final String? shoppingItemId;
  final String title;
  final String? qtyText;
  final String? unit;
  final num plannedQty;
  final num purchasedQty;
  final num substituteQty;
  final num remainingQty;
  final String status;
  final bool claimReleased;
  final String? claimedBy;

  factory RunItem.fromJson(dynamic raw) {
    final j = asMap(raw);
    return RunItem(
      id: asString(j['id']),
      kind: asString(j['kind'], fallback: 'planned'),
      shoppingItemId: asNullableString(j['shopping_item_id']),
      title: asString(j['title']),
      qtyText: asNullableString(j['qty_text']),
      unit: asNullableString(j['unit']),
      plannedQty: asNum(j['planned_qty']),
      purchasedQty: asNum(j['purchased_qty']),
      substituteQty: asNum(j['substitute_qty']),
      remainingQty: asNum(j['remaining_qty']),
      status: asString(j['status'], fallback: 'planned'),
      claimReleased: asBool(j['claim_released']),
      claimedBy: asNullableString(j['claimed_by']),
    );
  }

  RunItemStatus get itemStatus => runItemStatusFrom(status);

  bool get isExtra => kind == 'extra' || itemStatus == RunItemStatus.extra;

  bool get isPlanned => kind == 'planned' && !isExtra;

  /// 匹配步骤回写购物清单时使用的引用（shopping_items.id 优先，退回 run item id）。
  String get matchReference =>
      (shoppingItemId != null && shoppingItemId!.isNotEmpty)
      ? shoppingItemId!
      : id;
}

class RunSummary {
  const RunSummary({
    required this.planned,
    required this.bought,
    required this.partial,
    required this.remaining,
    required this.substitute,
    required this.extra,
  });

  final int planned;
  final int bought;
  final int partial;
  final int remaining;
  final int substitute;
  final int extra;

  factory RunSummary.fromItems(List<RunItem> items) {
    int count(RunItemStatus s) =>
        items.where((it) => it.itemStatus == s).length;
    return RunSummary(
      planned: count(RunItemStatus.planned),
      bought: count(RunItemStatus.bought),
      partial: count(RunItemStatus.partial),
      remaining: count(RunItemStatus.remaining),
      substitute: count(RunItemStatus.substitute),
      extra: count(RunItemStatus.extra),
    );
  }

  /// 匹配完成后仍有缺口的计划项数量（部分买到 + 完全没买到）。
  int get shortfallCount => partial + remaining;
}

class ShoppingRun {
  const ShoppingRun({
    required this.runId,
    required this.title,
    required this.status,
    required this.version,
    required this.receiptId,
    required this.items,
    required this.summary,
    required this.createdAt,
    required this.updatedAt,
    required this.matchedAt,
    required this.undoneAt,
  });

  final String runId;
  final String title;
  final String status;
  final int version;
  final String? receiptId;
  final List<RunItem> items;
  final RunSummary summary;
  final String? createdAt;
  final String? updatedAt;
  final String? matchedAt;
  final String? undoneAt;

  factory ShoppingRun.fromJson(dynamic raw) {
    final j = asMap(raw);
    final items = <RunItem>[
      for (final it in asList(j['items'])) RunItem.fromJson(it),
    ];
    return ShoppingRun(
      runId: asString(j['run_id']),
      title: asString(j['title']),
      status: asString(j['status'], fallback: 'unknown'),
      version: asInt(j['version']),
      receiptId: asNullableString(j['receipt_id']),
      items: items,
      summary: RunSummary.fromItems(items),
      createdAt: asNullableString(j['created_at']),
      updatedAt: asNullableString(j['updated_at']),
      matchedAt: asNullableString(j['matched_at']),
      undoneAt: asNullableString(j['undone_at']),
    );
  }

  ShoppingRunStatus get runStatus => shoppingRunStatusFrom(status);
  bool get isOpen => runStatus == ShoppingRunStatus.open;
  bool get isMatched => runStatus == ShoppingRunStatus.matched;
  bool get isUndone => runStatus == ShoppingRunStatus.undone;

  List<RunItem> get plannedItems => <RunItem>[
    for (final it in items)
      if (it.isPlanned) it,
  ];

  /// 匹配结果的一句话结论。
  String get outcomeSummary {
    switch (runStatus) {
      case ShoppingRunStatus.open:
        return '还没确认这次买了什么';
      case ShoppingRunStatus.undone:
        return '这次确认已撤销，购物清单已恢复';
      case ShoppingRunStatus.matched:
        final parts = <String>[];
        if (summary.bought > 0) parts.add('已买 ${summary.bought} 项');
        if (summary.partial > 0) parts.add('还差一些 ${summary.partial} 项');
        if (summary.remaining > 0) parts.add('仍缺 ${summary.remaining} 项');
        if (summary.substitute > 0) parts.add('替代品 ${summary.substitute} 项');
        if (summary.extra > 0) parts.add('临时加购 ${summary.extra} 项');
        if (parts.isEmpty) return '已确认，没有需要更新的项目';
        return parts.join(' · ');
      case ShoppingRunStatus.unknown:
        return '购物清单状态待确认';
    }
  }
}

/// 清单结果中某一项的「数量说明」（owner 视图，含计划/买到/还差）。
String runItemQuantityDetail(RunItem item) {
  String q(num v) => formatQtyWithSuffix(v, item.qtyText).trim();
  switch (item.itemStatus) {
    case RunItemStatus.bought:
      return '计划 ${q(item.plannedQty)} · 已买 ${q(item.purchasedQty)}';
    case RunItemStatus.partial:
      final parts = <String>['计划 ${q(item.plannedQty)}'];
      if (item.purchasedQty > 0) parts.add('已买 ${q(item.purchasedQty)}');
      if (item.substituteQty > 0) parts.add('替代 ${q(item.substituteQty)}');
      parts.add('还差 ${q(item.remainingQty)}');
      return parts.join(' · ');
    case RunItemStatus.remaining:
      return '计划 ${q(item.plannedQty)} · 仍缺 ${q(item.remainingQty)}';
    case RunItemStatus.substitute:
      return '计划 ${q(item.plannedQty)} · 替代 ${q(item.substituteQty)}';
    case RunItemStatus.extra:
      return '临时加购 ${q(item.purchasedQty)}';
    case RunItemStatus.planned:
      return '计划 ${q(item.plannedQty)}';
    case RunItemStatus.unknown:
      return item.qtyText ?? '';
  }
}

// ---------------------------------------------------------------------------
// 家庭只读视图（只含 title / qty / status，绝无价格）
// ---------------------------------------------------------------------------

class FamilyRunItem {
  const FamilyRunItem({
    required this.title,
    required this.qty,
    required this.status,
  });

  final String title;
  final String qty;
  final String status;

  factory FamilyRunItem.fromJson(dynamic raw) {
    final j = asMap(raw);
    return FamilyRunItem(
      title: asString(j['title']),
      qty: asString(j['qty']),
      status: asString(j['status']),
    );
  }
}

class FamilyRunResult {
  const FamilyRunResult({
    required this.runId,
    required this.title,
    required this.status,
    required this.items,
  });

  final String runId;
  final String title;
  final String status;
  final List<FamilyRunItem> items;

  factory FamilyRunResult.fromJson(dynamic raw) {
    final j = asMap(raw);
    return FamilyRunResult(
      runId: asString(j['run_id']),
      title: asString(j['title']),
      status: asString(j['status']),
      items: <FamilyRunItem>[
        for (final it in asList(j['items'])) FamilyRunItem.fromJson(it),
      ],
    );
  }

  ShoppingRunStatus get runStatus => shoppingRunStatusFrom(status);
}

/// 家庭视图的数量展示：partial/remaining 的 qty 是「还差多少」。
String familyItemQtyText(FamilyRunItem item) {
  final status = runItemStatusFrom(item.status);
  if (status == RunItemStatus.partial || status == RunItemStatus.remaining) {
    return '还差 ${item.qty}';
  }
  if (status == RunItemStatus.substitute) return '替代 ${item.qty}';
  return item.qty;
}

// ---------------------------------------------------------------------------
// 购物清单可选候选（/api/shopping 的开放项）
// ---------------------------------------------------------------------------

class ShoppingCandidate {
  const ShoppingCandidate({
    required this.id,
    required this.title,
    required this.qtyText,
    required this.claimedBy,
    required this.isDone,
  });

  final String id;
  final String title;
  final String qtyText;
  final String? claimedBy;
  final bool isDone;

  factory ShoppingCandidate.fromJson(dynamic raw) {
    final j = asMap(raw);
    return ShoppingCandidate(
      id: asString(j['id']),
      title: asString(j['title']),
      qtyText: asString(j['qty'], fallback: '1'),
      claimedBy: asNullableString(j['claimed_by']),
      isDone: asBool(j['is_done']),
    );
  }

  String get quantityLabel => qtyText.trim().isEmpty ? '1' : qtyText.trim();
}

/// 服务端 createShoppingRun 的认领规则：未删除、未完成、本人所有、未被别人认领。
bool isShoppingItemClaimable(
  Map<String, dynamic> row, {
  required String memberId,
  required String memberName,
}) {
  if (row['deleted_at'] != null) return false;
  if (asBool(row['is_done'])) return false;
  final owner = asString(row['owner_id']);
  if (memberId.isNotEmpty && owner.isNotEmpty && owner != memberId) {
    return false;
  }
  final claimer = asString(row['claimed_by']).trim();
  if (claimer.isEmpty) return true;
  if (memberId.isNotEmpty && claimer == memberId) return true;
  if (memberName.isNotEmpty && claimer == memberName) return true;
  return false;
}

// ---------------------------------------------------------------------------
// 冲突差异与失败信息
// ---------------------------------------------------------------------------

class PayloadDifference {
  const PayloadDifference({
    required this.field,
    required this.stored,
    required this.incoming,
  });

  final String field;
  final dynamic stored;
  final dynamic incoming;

  factory PayloadDifference.fromJson(dynamic raw) {
    final j = asMap(raw);
    return PayloadDifference(
      field: asString(j['field']),
      stored: j['stored'],
      incoming: j['incoming'],
    );
  }
}

const Map<String, String> _kPayloadFieldLabels = <String, String>{
  'merchant': '商户',
  'occurred_at': '消费时间',
  'subtotal_cents': '商品小计（分）',
  'discount_cents': '优惠（分）',
  'surcharge_cents': '附加费（分）',
  'paid_cents': '实付（分）',
  'items': '商品明细',
  'items.length': '商品条数',
  'matched_payment_event_id': '关联支付事件',
  'matched_shopping_ids': '同时勾选的购物项',
  'receipt_url': '小票图片',
  'note': '备注',
  'category': '分类',
  'run_id': '关联购物清单',
  'ai_batch_id': 'AI 批次',
  'ai_sub_item_ids': 'AI 子项',
  'release_remaining_claims': '释放未买够的认领',
  'release_item_ids': '指定释放的购物项',
};

const Map<String, String> _kItemFieldLabels = <String, String>{
  'name': '名称',
  'qty': '数量',
  'unit': '单位',
  'unit_price_cents': '单价（分）',
  'line_total_cents': '小计（分）',
  'is_food': '是否食材',
  'est_shelf_days': '预计保质天数',
  'selected': '选中',
  'save_pantry': '存入库存',
  'record_price': '记录价格',
  'price_note': '价格备注',
  'discount_allocated': '已分摊优惠',
  'category': '分类',
  'shopping_item_id': '关联购物项',
  'substitute_for_shopping_item_id': '替代的购物项',
};

/// 把服务端 diff 的字段路径翻译成中文标签（未知字段原样显示）。
String payloadDifferenceLabel(String field) {
  final direct = _kPayloadFieldLabels[field];
  if (direct != null) return direct;
  final lengthMatch = RegExp(r'^items\.length$').firstMatch(field);
  if (lengthMatch != null) return '商品条数';
  final itemField = RegExp(r'^items\[(\d+)\]\.(.+)$').firstMatch(field);
  if (itemField != null) {
    final index = int.tryParse(itemField.group(1)!) ?? 0;
    final key = itemField.group(2)!;
    return '第 ${index + 1} 项 · ${_kItemFieldLabels[key] ?? key}';
  }
  final itemOnly = RegExp(r'^items\[(\d+)\]$').firstMatch(field);
  if (itemOnly != null) {
    final index = int.tryParse(itemOnly.group(1)!) ?? 0;
    return '第 ${index + 1} 项';
  }
  if (field.startsWith('amounts.')) return '金额校验 · ${field.substring(8)}';
  return field;
}

/// diff 值的可读展示（金额字段额外显示人民币）。
String formatPayloadDifferenceValue(String field, dynamic value) {
  if (value == null) return '（空）';
  final isCentsField = field.endsWith('_cents') || field.contains('_cents.');
  if (value is bool) return value ? '是' : '否';
  if (value is num) {
    if (isCentsField && value is int) return '${formatCents(value)}（$value 分）';
    return formatQty(value);
  }
  if (value is String) return value.isEmpty ? '（空）' : value;
  if (value is List) {
    if (value.isEmpty) return '（空）';
    return value
        .map((e) {
          if (e is Map) {
            final m = asMap(e);
            final name = asString(m['name'] ?? m['title']);
            final qty = asString(m['qty']);
            if (name.isNotEmpty || qty.isNotEmpty) {
              return '$name × $qty'.trim();
            }
          }
          return '$e';
        })
        .join('、');
  }
  if (value is Map) return jsonEncode(value);
  return value.toString();
}
